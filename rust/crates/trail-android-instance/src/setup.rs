//! The managed release and a developer-supplied installation are mutually exclusive.
//! Every open holds a shared lease from verification until the control is dropped.
use std::path::PathBuf;

use trail_device::{
    PlatformComponentDistribution, PlatformComponentFact, PlatformSetupFailureClass as Class,
    PlatformSetupProgressSink, PlatformSetupRunError, PlatformSetupRunFailure as Failure,
};
use trail_logging::LogValue;

use super::{AndroidInstanceEngine, LOG, Package, VERSION, distribution};

const LICENSE_ID: &str = "apksim-0.105.0";

fn failed(class: Class, message: impl ToString) -> Failure {
    PlatformSetupRunError::failed(class, message.to_string()).into()
}

impl AndroidInstanceEngine {
    pub fn with_install_directory(mut self, root: PathBuf) -> Self {
        if self.package.binary.as_os_str().is_empty() && self.package.launcher.is_empty() && self.package.jar.is_empty()
        {
            self.package = Package::pinned(root.join(distribution::DIRECTORY).join("apksim"));
            self.managed = Some(root);
        }
        self
    }

    pub fn package_folders(&self) -> Vec<PathBuf> {
        let mut folders: Vec<_> = self.managed.iter().cloned().collect();
        if let Some(parent) = self.package.binary.parent().filter(|p| p.is_absolute()) {
            folders.extend([parent.to_owned(), parent.join("work")]);
        }
        folders
    }

    pub fn license_id(&self) -> Option<&'static str> {
        self.managed.as_ref().map(|_| LICENSE_ID)
    }

    pub fn license_text(&self) -> String {
        format!(
            "apksim {VERSION} — {}\n\nCopyright 2026 The apksim authors.\n\nThis separate program includes Eclipse Temurin (GPLv2 with the Classpath Exception). Review its license and third-party notices before installing.\nhttps://openjdk.org/legal/gplv2+ce.html\nhttps://github.com/aglose/apksim/blob/v{VERSION}/THIRD-PARTY-NOTICES.md\n\n{}",
            distribution::URL,
            include_str!("../../../../LICENSE")
        )
    }

    pub async fn setup_component(&self) -> PlatformComponentFact {
        let package = self.package.clone();
        let installed = match tokio::task::spawn_blocking(move || package.verify()).await {
            Ok(Ok(())) => true,
            Ok(Err(error)) => {
                LOG.debug("Android app instance package unavailable", &[("error.code", LogValue::public(error.code))]);
                false
            }
            Err(error) => {
                LOG.debug("Package check interrupted", &[("error.type", LogValue::error_type(&error))]);
                false
            }
        };
        let distribution = self.managed.as_ref().map(|root| PlatformComponentDistribution {
            source: distribution::URL.into(),
            version: VERSION.into(),
            license_id: LICENSE_ID.into(),
            download_bytes: distribution::DOWNLOAD_BYTES,
            managed: root.join(distribution::DIRECTORY).is_dir(),
        });
        PlatformComponentFact {
            id: "app-instance".into(),
            installed,
            version: installed.then(|| VERSION.into()),
            path: installed.then(|| self.package.binary.display().to_string()),
            distribution,
        }
    }

    pub fn peak_bytes(&self) -> i64 {
        distribution::PEAK_BYTES
    }

    pub async fn install(&self, licenses: &[String], progress: PlatformSetupProgressSink) -> Result<(), Failure> {
        let root = self.managed.as_ref().ok_or_else(|| failed(Class::Tool, "External package"))?;
        if !licenses.iter().any(|id| id == LICENSE_ID) {
            return Err(failed(Class::Tool, "License not accepted"));
        }
        distribution::install(root, progress).await
    }

    pub async fn remove(&self) -> Result<(), Failure> {
        let root = self.managed.clone().ok_or_else(|| failed(Class::Tool, "External package"))?;
        let guard = self
            .usage
            .clone()
            .try_write_owned()
            .map_err(|_| failed(Class::Tool, "Close Android app instances before removing apksim."))?;
        trail_host::secure_fs::validate_private_directory(&root).map_err(|e| failed(Class::Disk, e))?;
        let path = root.join(distribution::DIRECTORY);
        if !path.symlink_metadata().map_err(|e| failed(Class::Disk, e))?.is_dir() {
            return Err(failed(Class::Integrity, "Expected a managed installation directory"));
        }
        let trash =
            tempfile::Builder::new().prefix(".remove-").tempdir_in(&root).map_err(|e| failed(Class::Disk, e))?;
        std::fs::rename(path, trash.path().join(distribution::DIRECTORY)).map_err(|e| failed(Class::Disk, e))?;
        drop(guard);
        tokio::task::spawn_blocking(move || trash.close())
            .await
            .map_err(|e| failed(Class::Tool, e))?
            .map_err(|e| failed(Class::Disk, e))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use trail_base::ContinuousRuntimeClock;

    fn fixture() -> (tempfile::TempDir, AndroidInstanceEngine) {
        let root = tempfile::tempdir().unwrap();
        let directory = root.path().join("engines");
        trail_host::secure_fs::create_directory_in_shared_place(&directory).unwrap();
        let engine = AndroidInstanceEngine {
            package: Package::pinned(directory.join(distribution::DIRECTORY).join("apksim")),
            directory: root.path().join("instances"),
            managed: Some(directory),
            clock: ContinuousRuntimeClock::shared(),
            usage: Default::default(),
        };
        (root, engine)
    }

    #[tokio::test]
    async fn detecting_a_missing_package_does_not_install_or_accept_terms() {
        let (_root, engine) = fixture();
        let fact = engine.setup_component().await;
        assert!(!fact.installed);
        let package = fact.distribution.unwrap();
        assert!(!package.managed);
        assert_eq!(package.license_id, LICENSE_ID);
        assert!(engine.install(&[], Arc::new(|_| panic!("unexpected progress"))).await.is_err());
        assert!(!engine.package.binary.exists());
    }

    #[tokio::test]
    async fn removal_respects_live_controls_and_external_packages() {
        let (_root, mut engine) = fixture();
        let path = engine.package.binary.parent().unwrap().to_owned();
        std::fs::create_dir(&path).unwrap();
        let lease = engine.usage.clone().read_owned().await;
        assert!(engine.remove().await.is_err());
        drop(lease);
        let managed = engine.managed.take();
        assert!(engine.remove().await.is_err());
        assert!(path.exists());
        engine.managed = managed;
        engine.remove().await.unwrap();
        assert!(!path.exists());
    }
}
