//! The appsim release Trail installs. A developer-supplied package takes its place.
use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_instance::packages::{EnginePackage, EngineRelease, PackagedEngine};

use super::{IosInstanceEngine, VERSION};

/// The digest of `SHA256SUMS` in the package, and the release itself. appsim has no binary release yet,
/// so Trail offers no installation: only `TRAIL_APPSIM` supplies one.
static RELEASE: Option<(&str, EngineRelease)> = None;

impl IosInstanceEngine {
    pub fn with_install_directory(mut self, root: PathBuf) -> Self {
        if let Some((manifest, release)) = &RELEASE
            && self.engine.binary.as_os_str().is_empty()
            && self.engine.manifest.is_empty()
        {
            let managed = EnginePackage::new(release, root);
            self.engine.binary = managed.directory().join("bin/appsim");
            self.engine.manifest = (*manifest).to_owned();
            self.managed = Some(managed);
        }
        self
    }
}

#[async_trait]
impl PackagedEngine for IosInstanceEngine {
    fn package(&self) -> Option<&EnginePackage> {
        self.managed.as_ref()
    }

    fn binary(&self) -> &Path {
        &self.engine.binary
    }

    fn version(&self) -> &'static str {
        VERSION
    }

    async fn verify(&self) -> TrailResult<()> {
        self.engine.verify().await
    }
}
