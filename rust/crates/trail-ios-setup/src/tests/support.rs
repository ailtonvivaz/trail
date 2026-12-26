use std::path::PathBuf;
use std::sync::Arc;
use std::time::SystemTime;

use async_trait::async_trait;
use trail_base::{Buffering, event_stream};
use trail_device::HostDiskSpace;
use trail_ios_toolchain::{IosSimulatorToolchain, IosSimulatorToolchainSelection, IosSimulatorVersion};

use crate::disk_space::HostDiskSpaceReading;
use crate::download_index::{SimulatorDownloadIndex, SimulatorIndexFetchError, SimulatorIndexFetching};
use crate::provider::{ChangesSource, IosSetupParts, ToolchainResolution};

pub const DEVELOPER_DIRECTORY: &str = "/Applications/Xcode.app/Contents/Developer";

pub fn toolchain() -> IosSimulatorToolchain {
    IosSimulatorToolchain {
        developer_directory: PathBuf::from(DEVELOPER_DIRECTORY),
        xcode_version: "27.2".to_owned(),
        xcode_build_version: Some("27B48".to_owned()),
        version: IosSimulatorVersion::new(27, 2),
        simulator_kit_path: PathBuf::from(
            "/Applications/Xcode.app/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        ),
        selection: IosSimulatorToolchainSelection::XcodeSelect,
        stepped_over: None,
    }
}

pub struct FakeFetcher(pub Vec<u8>);

#[async_trait]
impl SimulatorIndexFetching for FakeFetcher {
    async fn fetch(&self) -> Result<Vec<u8>, SimulatorIndexFetchError> {
        Ok(self.0.clone())
    }
}

pub struct FakeDisk(pub i64);

impl HostDiskSpaceReading for FakeDisk {
    fn read(&self) -> Option<HostDiskSpace> {
        Some(HostDiskSpace { free_bytes: self.0, volume: "/".to_owned() })
    }
}

pub fn index(cache_file: PathBuf, data: &str) -> SimulatorDownloadIndex {
    SimulatorDownloadIndex::with_sources(
        cache_file,
        Arc::new(FakeFetcher(data.as_bytes().to_vec())),
        Arc::new(SystemTime::now),
    )
}

pub fn finished_changes() -> ChangesSource {
    Arc::new(|| {
        let (sender, stream) = event_stream(Buffering::Newest(1));
        sender.finish();
        stream
    })
}

/// Parts over fakes, with the index cached in a folder that lives as long as the returned guard.
pub fn parts(resolution: ToolchainResolution, index_data: &str, free: i64) -> (IosSetupParts, tempfile::TempDir) {
    let folder = tempfile::tempdir().unwrap();
    let index = index(folder.path().join("simulator-index.plist"), index_data);
    let mut parts = IosSetupParts::new(Arc::new(move || resolution.clone()), index);
    parts.disk = Arc::new(FakeDisk(free));
    parts.device_set_changes = finished_changes();
    parts.runtime_changes = finished_changes();
    (parts, folder)
}
