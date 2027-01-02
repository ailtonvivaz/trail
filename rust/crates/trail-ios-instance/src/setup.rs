//! The appsim release Trail installs. A developer-supplied package takes its place.
use std::path::{Path, PathBuf};

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_instance::packages::{EnginePackage, EngineRelease, PackagedEngine};

use super::{IosInstanceEngine, VERSION};
use crate::channel::Engine;

/// The digest of `SHA256SUMS` in the package.
const MANIFEST: &str = "475d24ce34f3ad4d6ae4b0f7cd98e1a0c0f6bcd9be97aefec16cac6ae2ee104b";

static RELEASE: EngineRelease = EngineRelease {
    name: "appsim",
    version: VERSION,
    directory: "appsim-0.1.1-macos-arm64",
    url: "https://github.com/ailtonvivaz/appsim/releases/download/v0.1.1/appsim-0.1.1-macos-arm64.tar.gz",
    sha256: "ff25ab5b5c92d97350feafef03318bec8bdabedbc84e9933594087cb86c98148",
    download_bytes: 2_367_001,
    peak_bytes: 20_000_000,
    license_id: "appsim-0.1.1",
    license,
    verify: |directory| {
        // The check reads only the package. No copy runs, so there is no state folder.
        Engine { binary: directory.join("bin/appsim"), manifest: MANIFEST.into(), root: PathBuf::new() }
            .verify_package()
    },
    link: |_, _| None,
};

fn license() -> String {
    format!(
        "appsim {VERSION} — {}\n\nCopyright 2026 Ailton Vieira Pinto Filho.\n\nThis separate program includes software derived from simless, Copyright 2026 Abacus.AI, Inc., under the same license. The notices of its other components are in the licenses folder of the package.\nhttps://github.com/abacusai/simless\n\n{}",
        RELEASE.url,
        include_str!("../../../../LICENSE")
    )
}

impl IosInstanceEngine {
    pub fn with_install_directory(mut self, root: PathBuf) -> Self {
        if self.engine.binary.as_os_str().is_empty() && self.engine.manifest.is_empty() {
            let managed = EnginePackage::new(&RELEASE, root);
            self.engine.binary = managed.directory().join("bin/appsim");
            self.engine.manifest = MANIFEST.into();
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_external_package_is_never_replaced_by_the_managed_one() {
        let clock = trail_base::ContinuousRuntimeClock::shared();
        let mut engine = IosInstanceEngine::new("/Users/dev/instances".into(), clock);
        engine.engine.binary = "/opt/appsim/bin/appsim".into();
        engine.engine.manifest = String::new();
        let engine = engine.with_install_directory("/Users/dev/engines".into());
        assert!(engine.package().is_none());
        assert_eq!(engine.binary(), Path::new("/opt/appsim/bin/appsim"));
    }

    #[test]
    fn the_release_names_its_version_everywhere() {
        let folder = format!("appsim-{VERSION}-macos-arm64");
        assert_eq!(RELEASE.directory, folder);
        assert_eq!(RELEASE.license_id, format!("appsim-{VERSION}"));
        assert!(RELEASE.url.ends_with(&format!("/v{VERSION}/{folder}.tar.gz")), "{}", RELEASE.url);
    }
}
