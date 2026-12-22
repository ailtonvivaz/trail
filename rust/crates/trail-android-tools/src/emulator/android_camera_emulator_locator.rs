//! How Trail reaches a running Emulator's own control endpoint (gRPC) and camera scene.

use std::path::PathBuf;
use std::sync::Arc;

use trail_android::emulator::endpoint::{endpoint_for_avd, process_is_alive};
use trail_android_control::AndroidEmulatorControlling;
use trail_android_emulator::{
    AndroidAVDHome, AndroidEmulatorCameraScene, AndroidEmulatorEnvironmentFile, AndroidEmulatorSessionConnections,
    emulator_discovery_directory,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::ToolSessionContext;

/// How Trail reaches a running Emulator's camera.
#[derive(Clone)]
pub enum AndroidCameraEmulatorTarget {
    /// Booted by Trail (`-camera-back virtualscene`, token gRPC): sources switch live.
    Live { control: Arc<dyn AndroidEmulatorControlling>, environment_file: AndroidEmulatorEnvironmentFile },
    /// Booted some other way (Android Studio, another `-camera-back`), or not running: the scene
    /// can only be staged in `environment.ini` for the next boot Trail starts. `camera_back` is
    /// what this boot's camera shows.
    Staged { camera_back: Option<String>, environment_file: AndroidEmulatorEnvironmentFile },
}

pub trait AndroidCameraEmulatorLocating: Send + Sync {
    /// The Emulator of the Session in `context`. A live target rides the Session's own gRPC
    /// connection.
    fn target(&self, context: &ToolSessionContext) -> TrailResult<AndroidCameraEmulatorTarget>;

    /// The Session's gRPC connection to its Emulator, whatever scene it was booted with. Fails
    /// when the Emulator has no control endpoint (not started by Trail): there is no console
    /// fallback.
    fn control(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn AndroidEmulatorControlling>> {
        match self.target(context)? {
            AndroidCameraEmulatorTarget::Live { control, .. } => Ok(control),
            AndroidCameraEmulatorTarget::Staged { .. } => {
                Err(emulator_control_unavailable(context.device_id().as_str()))
            }
        }
    }
}

pub fn emulator_control_unavailable(device_id: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The Android Emulator's control endpoint is not available. Restart the device from Trail.",
    )
    .detail("reason", "emulator_control_endpoint_unavailable")
    .detail("deviceId", device_id)
}

/// Reads the Emulator's own discovery file; without one (not running) the AVD's file is staged.
pub struct AndroidCameraDiscoveryLocator {
    pub avd_home: PathBuf,
    pub discovery_directory: Option<PathBuf>,
    pub session_connections: Arc<AndroidEmulatorSessionConnections>,
}

impl AndroidCameraDiscoveryLocator {
    /// The locator of this process's environment and Sessions.
    pub fn process() -> Self {
        Self {
            avd_home: AndroidAVDHome::directory(),
            discovery_directory: emulator_discovery_directory(),
            session_connections: AndroidEmulatorSessionConnections::process(),
        }
    }

    fn session_control(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn AndroidEmulatorControlling>> {
        let Some(session) = self.session_connections.connection(context.device_id(), context.generation()) else {
            return Err(TrailError::new(
                TrailErrorCode::SessionStale,
                "The Android Session's Emulator connection is gone; the generation ended.",
            )
            .retryable(true)
            .detail("deviceId", context.device_id().as_str())
            .detail("generation", context.generation().to_string()));
        };
        Ok(session.connection()?)
    }
}

impl AndroidCameraEmulatorLocating for AndroidCameraDiscoveryLocator {
    fn target(&self, context: &ToolSessionContext) -> TrailResult<AndroidCameraEmulatorTarget> {
        let avd_name = context.device_id().native_identifier();
        let fallback = AndroidEmulatorEnvironmentFile::for_avd(avd_name, &self.avd_home);
        let endpoint = self
            .discovery_directory
            .as_deref()
            .and_then(|directory| endpoint_for_avd(avd_name, directory, &process_is_alive));
        let Some(endpoint) = endpoint else {
            return Ok(AndroidCameraEmulatorTarget::Staged { camera_back: None, environment_file: fallback });
        };
        let environment_file = endpoint.avd_directory.as_deref().map_or(fallback, AndroidEmulatorEnvironmentFile::new);
        if endpoint.camera_back() != Some(AndroidEmulatorCameraScene::CAMERA_BACK_VALUE) || endpoint.token.is_none() {
            return Ok(AndroidCameraEmulatorTarget::Staged {
                camera_back: endpoint.camera_back().map(str::to_owned),
                environment_file,
            });
        }
        Ok(AndroidCameraEmulatorTarget::Live { control: self.session_control(context)?, environment_file })
    }

    fn control(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn AndroidEmulatorControlling>> {
        self.session_control(context)
    }
}
