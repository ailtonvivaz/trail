use std::path::PathBuf;

use trail_ios_toolchain::IosSimulatorConfiguration;

/// The files of one Simulator the daemon and the injected library share.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosSimulatorHooksPaths {
    pub directory: PathBuf,
    pub network_config: PathBuf,
    pub network_handshake: PathBuf,
    pub camera_config: PathBuf,
    pub camera_handshake: PathBuf,
    pub camera_capture_state: PathBuf,
}

impl IosSimulatorHooksPaths {
    pub fn new(configuration: &IosSimulatorConfiguration, native_identifier: &str) -> Self {
        let safe: String =
            native_identifier.chars().map(|c| if c.is_alphanumeric() || ".-_".contains(c) { c } else { '_' }).collect();
        let directory = configuration.data_directory.join("hooks").join("ios").join(safe);
        Self {
            network_config: directory.join("network.json"),
            network_handshake: directory.join("network-handshake.json"),
            camera_config: directory.join("camera.json"),
            camera_handshake: directory.join("camera-handshake.json"),
            camera_capture_state: directory.join("camera-capture.json"),
            directory,
        }
    }
}

/// The Session generation that owns one hooks domain on a Simulator.
///
/// Network and Camera may coexist, but a stale Session generation cannot replace or clear a domain
/// a newer generation owns.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HookOwnerIdentity {
    pub session_id: String,
    pub generation: u64,
}

impl HookOwnerIdentity {
    pub fn new(session_id: impl Into<String>, generation: u64) -> Self {
        Self { session_id: session_id.into(), generation }
    }
}
