//! The apksim release Trail installs. A developer-supplied installation takes its place.
use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_instance::packages::{EnginePackage, EngineRelease, PackagedEngine};

use super::{AndroidInstanceEngine, Package, VERSION};

static RELEASE: EngineRelease = EngineRelease {
    name: "apksim",
    version: VERSION,
    directory: "apksim-0.112.0-macos-arm64",
    url: "https://github.com/aglose/apksim/releases/download/v0.112.0/apksim-0.112.0-macos-arm64.tar.gz",
    sha256: "4855945df8fe340233fa1f616b961f3a52d3dae9ba984f8f7242d5a62463dc27",
    download_bytes: 351_818_160,
    peak_bytes: 1_000_000_000,
    license_id: "apksim-0.112.0",
    license,
    verify: |directory| Package::pinned(directory.join("apksim")).verify(),
    link,
};

fn license() -> String {
    format!(
        "apksim {VERSION} — {}\n\nCopyright 2026 The apksim authors.\n\nThis separate program includes Eclipse Temurin (GPLv2 with the Classpath Exception). Review its license and third-party notices before installing.\nhttps://openjdk.org/legal/gplv2+ce.html\nhttps://github.com/aglose/apksim/blob/v{VERSION}/THIRD-PARTY-NOTICES.md\n\n{}",
        RELEASE.url,
        include_str!("../../../../LICENSE")
    )
}

/// The bundled JRE shares license files between modules. Only these links are part of the release.
fn link(path: &Path, target: &Path) -> Option<PathBuf> {
    let legal = Path::new(RELEASE.directory).join("work/jre/legal");
    let relative = path.strip_prefix(&legal).ok()?;
    let file = relative.file_name()?.to_str()?;
    (relative.components().count() == 2
        && matches!(file, "ADDITIONAL_LICENSE_INFO" | "ASSEMBLY_EXCEPTION" | "LICENSE" | "cldr.md")
        && target == Path::new("../java.base").join(file))
    .then(|| legal.join("java.base").join(file))
}

impl AndroidInstanceEngine {
    pub fn with_install_directory(mut self, root: PathBuf) -> Self {
        if self.package.binary.as_os_str().is_empty() && self.package.launcher.is_empty() && self.package.jar.is_empty()
        {
            let managed = EnginePackage::new(&RELEASE, root);
            self.package = Package::pinned(managed.directory().join("apksim"));
            self.managed = Some(managed);
        }
        self
    }
}

#[async_trait]
impl PackagedEngine for AndroidInstanceEngine {
    fn package(&self) -> Option<&EnginePackage> {
        self.managed.as_ref()
    }

    fn binary(&self) -> &Path {
        &self.package.binary
    }

    fn version(&self) -> &'static str {
        VERSION
    }

    async fn verify(&self) -> TrailResult<()> {
        let package = self.package.clone();
        tokio::task::spawn_blocking(move || package.verify()).await.map_err(|_| super::storage::unavailable())?
    }

    fn folders(&self) -> Vec<PathBuf> {
        let mut folders: Vec<_> = self.managed.iter().map(|package| package.root().to_owned()).collect();
        if let Some(parent) = self.package.binary.parent().filter(|path| path.is_absolute()) {
            folders.extend([parent.to_owned(), parent.join("work")]);
        }
        folders
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_shared_notices_of_the_java_runtime_are_links() {
        let legal = Path::new(RELEASE.directory).join("work/jre/legal");
        let notice = legal.join("java.xml/LICENSE");
        assert_eq!(link(&notice, Path::new("../java.base/LICENSE")), Some(legal.join("java.base/LICENSE")));
        for (path, target) in [
            (notice.clone(), "../../../../../../outside"),
            (notice, "../java.base/cldr.md"),
            (legal.join("java.xml/other"), "../java.base/other"),
            (Path::new(RELEASE.directory).join("apksim"), "../java.base/LICENSE"),
        ] {
            assert_eq!(link(&path, Path::new(target)), None, "{}", path.display());
        }
    }

    #[test]
    fn an_external_package_is_never_replaced_by_the_managed_one() {
        let clock = trail_base::ContinuousRuntimeClock::shared();
        let mut engine = AndroidInstanceEngine::new("/Users/dev/instances".into(), clock);
        engine.package = Package { binary: "/opt/apksim/apksim".into(), launcher: String::new(), jar: String::new() };
        let engine = engine.with_install_directory("/Users/dev/engines".into());
        assert!(engine.package().is_none());
        assert_eq!(engine.binary(), Path::new("/opt/apksim/apksim"));
    }
}
