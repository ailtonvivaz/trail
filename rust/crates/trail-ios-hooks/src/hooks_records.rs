//! The JSON files the daemon and the injected library exchange.

use std::io;

use serde::{Deserialize, Serialize};
use trail_logging::LogValue;

use crate::LOG;
use crate::files::{read_if_present, remove_if_present, write_atomically};
use crate::hooks_paths::IosSimulatorHooksPaths;

/// `network.json`; the default is the disabled one.
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct NetworkConfig {
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub port: Option<i64>,
    #[serde(rename = "captureId", skip_serializing_if = "Option::is_none")]
    pub traffic_id: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handshake_path: Option<String>,
    #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub generation: Option<u64>,
}

/// `camera.json`; the default is the disabled one.
#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct CameraConfig {
    pub enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub handshake_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_state_path: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "sessionId", skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub generation: Option<u64>,
}

#[derive(Debug, Deserialize)]
pub(crate) struct NetworkHandshake {
    #[serde(rename = "bundleId")]
    pub bundle_id: String,
    #[serde(rename = "captureId")]
    pub traffic_id: String,
    #[serde(rename = "pid")]
    pub process_id: i64,
}

#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct CameraHandshake {
    #[serde(rename = "bundleId")]
    pub bundle_id: String,
    #[serde(rename = "pid")]
    pub process_id: i64,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct CameraCaptureStateFile {
    #[serde(rename = "bundleId")]
    pub bundle_id: String,
    #[serde(rename = "pid")]
    pub process_id: i64,
    pub active_sessions: i64,
    pub has_captured: bool,
}

pub(crate) fn write_record<T: Serialize>(value: &T, path: &std::path::Path) -> io::Result<()> {
    write_atomically(path, &serde_json::to_vec(value)?)
}

/// The hook files as they were before a mutation.
pub(crate) struct LocalSnapshot {
    contents: [Option<Vec<u8>>; 5],
}

const LABELS: [&str; 5] =
    ["network config", "network handshake", "camera config", "camera handshake", "camera capture state"];

fn files(paths: &IosSimulatorHooksPaths) -> [&std::path::Path; 5] {
    [
        &paths.network_config,
        &paths.network_handshake,
        &paths.camera_config,
        &paths.camera_handshake,
        &paths.camera_capture_state,
    ]
}

impl LocalSnapshot {
    pub(crate) fn take(paths: &IosSimulatorHooksPaths) -> io::Result<Self> {
        let mut contents: [Option<Vec<u8>>; 5] = Default::default();
        for (slot, path) in contents.iter_mut().zip(files(paths)) {
            *slot = read_if_present(path)?;
        }
        Ok(Self { contents })
    }

    /// Puts every file back; `false` when one could not be.
    pub(crate) fn restore(&self, paths: &IosSimulatorHooksPaths) -> bool {
        let mut restored = true;
        for ((data, path), label) in self.contents.iter().zip(files(paths)).zip(LABELS) {
            let result = match data {
                Some(data) => write_atomically(path, data),
                None => remove_if_present(path),
            };
            if let Err(error) = result {
                restored = false;
                LOG.debug(
                    "Failed to restore local iOS hook state after mutation failure",
                    &[("artifact", LogValue::private(label)), ("cause", LogValue::error(&error))],
                );
            }
        }
        restored
    }
}
