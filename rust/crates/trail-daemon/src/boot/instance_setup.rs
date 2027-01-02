//! App instances use their own installer even when there is no SDK, emulator or simulator.
use async_trait::async_trait;
use std::sync::Arc;
use trail_base::{DevicePlatform, EventStream, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    PlatformSetupEntry, PlatformSetupLicense, PlatformSetupProgressSink, PlatformSetupProvider,
    PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
};
use trail_instance::packages::{COMPONENT, PackagedEngine};

pub(super) struct InstanceSetup {
    pub platform: DevicePlatform,
    pub engine: Arc<dyn PackagedEngine>,
    pub clock: SharedClock,
}

#[async_trait]
impl PlatformSetupProvider for InstanceSetup {
    fn platform(&self) -> DevicePlatform {
        self.platform
    }

    fn optional_component(&self) -> Option<&'static str> {
        Some(COMPONENT)
    }

    fn supported_components(&self) -> Vec<String> {
        self.engine.package().map(|_| COMPONENT.to_owned()).into_iter().collect()
    }

    fn changes(&self) -> EventStream<()> {
        trail_android_setup::watch_names(self.engine.folders(), self.clock.clone())
    }

    async fn detect(&self) -> PlatformSetupEntry {
        let fact = self.engine.component().await;
        let status = if fact.installed { PlatformSetupStatus::Ready } else { PlatformSetupStatus::NeedsAction };
        let mut entry = PlatformSetupEntry::new(self.platform, status);
        entry.components.push(fact);
        entry
    }

    async fn detect_requested(&self, requested: &PlatformSetupRunInput) -> TrailResult<PlatformSetupEntry> {
        let mut entry = self.detect().await;
        let fact = &entry.components[0];
        let (Some(package), Some(offer)) = (self.engine.package(), &fact.distribution) else { return Ok(entry) };
        if requested.components != [COMPONENT] {
            return Ok(entry);
        }
        let mut step = if requested.remove {
            if !offer.managed {
                return Ok(entry);
            }
            PlatformSetupStep::new(PlatformSetupStepKind::Remove)
        } else {
            // An outdated or damaged copy is replaced by a new download.
            if fact.installed {
                return Ok(entry);
            }
            entry.licenses.push(PlatformSetupLicense { id: offer.license_id.clone(), accepted: false });
            let mut step = PlatformSetupStep::new(PlatformSetupStepKind::Download);
            step.download_bytes = Some(offer.download_bytes);
            step.peak_disk_bytes = Some(package.release().peak_bytes);
            step
        };
        step.component = Some(COMPONENT.into());
        entry.plan.push(step);
        Ok(entry)
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        if let Some(package) = self.engine.package()
            && input.component.as_deref() == Some(COMPONENT)
            && input.components == [COMPONENT]
        {
            match (step, input.remove) {
                (PlatformSetupStepKind::Download, false) => {
                    return package.install(&input.accepted_licenses, progress).await;
                }
                (PlatformSetupStepKind::Remove, true) => return package.remove().await,
                _ => {}
            }
        }
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid app instance setup step.").into())
    }

    fn provides_license(&self, id: &str) -> bool {
        self.engine.package().is_some_and(|package| package.release().license_id == id)
    }

    async fn license_text(&self, id: &str) -> TrailResult<String> {
        match self.engine.package() {
            Some(package) if package.release().license_id == id => Ok((package.release().license)()),
            _ => Err(TrailError::new(TrailErrorCode::TargetNotFound, "Unknown app instance license.")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};
    use trail_instance::packages::{EnginePackage, EngineRelease};

    static RELEASE: EngineRelease = EngineRelease {
        name: "engine",
        version: "2.0",
        directory: "engine-2.0-macos-arm64",
        url: "https://example.com/engine.tar.gz",
        sha256: "00",
        download_bytes: 10,
        peak_bytes: 20,
        license_id: "engine-2.0",
        license: || "Terms".into(),
        verify: |path| if path.join("engine").is_file() { Ok(()) } else { Err(trail_instance::unavailable("engine")) },
        link: |_, _| None,
    };

    struct Engine(Option<EnginePackage>, PathBuf);

    #[async_trait]
    impl PackagedEngine for Engine {
        fn package(&self) -> Option<&EnginePackage> {
            self.0.as_ref()
        }
        fn binary(&self) -> &Path {
            &self.1
        }
        fn version(&self) -> &'static str {
            RELEASE.version
        }
        async fn verify(&self) -> TrailResult<()> {
            (RELEASE.verify)(self.1.parent().unwrap())
        }
    }

    async fn plan(setup: &InstanceSetup, remove: bool) -> Vec<(PlatformSetupStepKind, Option<i64>)> {
        let input = PlatformSetupRunInput { components: vec![COMPONENT.into()], remove, ..Default::default() };
        let entry = setup.detect_requested(&input).await.unwrap();
        assert_eq!(
            entry.licenses.len(),
            entry.plan.iter().filter(|s| s.kind == PlatformSetupStepKind::Download).count()
        );
        entry.plan.iter().map(|step| (step.kind, step.peak_disk_bytes)).collect()
    }

    #[tokio::test]
    async fn a_missing_old_or_damaged_engine_is_downloaded_and_any_copy_can_be_removed() {
        let root = tempfile::tempdir().unwrap();
        let package = EnginePackage::new(&RELEASE, root.path().to_owned());
        let current = package.directory();
        let engine = Arc::new(Engine(Some(package), current.join("engine")));
        let clock = trail_base::ContinuousRuntimeClock::shared();
        let setup = InstanceSetup { platform: DevicePlatform::Ios, engine, clock };
        let download = [(PlatformSetupStepKind::Download, Some(20))];
        let remove = [(PlatformSetupStepKind::Remove, None)];

        assert_eq!((plan(&setup, false).await, plan(&setup, true).await), (download.to_vec(), vec![]));
        let old = root.path().join("engine-1.0-macos-arm64");
        std::fs::create_dir(&old).unwrap();
        assert_eq!((plan(&setup, false).await, plan(&setup, true).await), (download.to_vec(), remove.to_vec()));
        std::fs::rename(&old, &current).unwrap();
        assert_eq!((plan(&setup, false).await, plan(&setup, true).await), (download.to_vec(), remove.to_vec()));
        std::fs::write(current.join("engine"), "").unwrap();
        assert_eq!((plan(&setup, false).await, plan(&setup, true).await), (vec![], remove.to_vec()));
    }

    #[tokio::test]
    async fn an_engine_without_a_release_offers_no_installation() {
        let clock = trail_base::ContinuousRuntimeClock::shared();
        let engine = Arc::new(Engine(None, "/opt/engine/engine".into()));
        let setup = InstanceSetup { platform: DevicePlatform::Ios, engine, clock };
        assert!(setup.supported_components().is_empty());
        assert!(plan(&setup, false).await.is_empty());
        assert_eq!(setup.detect().await.components[0].distribution, None);
        assert!(setup.license_text("engine-2.0").await.is_err());
    }
}
