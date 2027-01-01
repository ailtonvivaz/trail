//! A runtime source, and how the runtime's answers read as the Camera tool's.

use std::path::PathBuf;

use trail_base::TrailResult;
use trail_device::SafeDiagnostic;
use trail_tools::{
    CameraMutationOperation, CameraRuntimeSnapshot, CameraRuntimeState, CameraSource, CameraSourceKind,
    CameraTransactionDisposition, CameraTransactionReport,
};

use crate::camera_frame_composer::CameraFrameFit;
use crate::camera_runtime::{IosCameraRuntimePhase, IosCameraRuntimeSnapshot};
use crate::camera_runtime_error::IosCameraRuntimeError;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosCameraRuntimeSource {
    Image { file_path: PathBuf, fit: CameraFrameFit, mirror: bool },
    Video { file_path: PathBuf, fit: CameraFrameFit, mirror: bool },
    Webcam { device_id: Option<String>, fit: CameraFrameFit, mirror: bool },
}

impl IosCameraRuntimeSource {
    /// A still image writes once to the arena and holds no capture hardware or decode loop. Live
    /// sources run only while the target app has an active capture session.
    pub fn is_static(&self) -> bool {
        matches!(self, Self::Image { .. })
    }

    pub fn tool_value(&self) -> TrailResult<CameraSource> {
        let text = |path: &PathBuf| Some(path.to_string_lossy().into_owned());
        let (kind, path, webcam_id, fit, mirror) = match self {
            Self::Image { file_path, fit, mirror } => (CameraSourceKind::Image, text(file_path), None, fit, mirror),
            Self::Video { file_path, fit, mirror } => (CameraSourceKind::Video, text(file_path), None, fit, mirror),
            Self::Webcam { device_id, fit, mirror } => (CameraSourceKind::Webcam, None, device_id.clone(), fit, mirror),
        };
        CameraSource::new(kind, path, webcam_id, fit.tool_value(), Some(*mirror))
    }
}

impl TryFrom<&CameraSource> for IosCameraRuntimeSource {
    type Error = IosCameraRuntimeError;

    fn try_from(source: &CameraSource) -> Result<Self, Self::Error> {
        let (fit, mirror) = (CameraFrameFit::from(source.fit), source.mirror);
        let path = |missing: &str| {
            source.path.as_ref().map(PathBuf::from).ok_or_else(|| IosCameraRuntimeError::InvalidSource(missing.into()))
        };
        Ok(match source.kind {
            CameraSourceKind::Pattern | CameraSourceKind::Blue | CameraSourceKind::Red => {
                return Err(IosCameraRuntimeError::InvalidSource("Unsupported camera source.".into()));
            }
            CameraSourceKind::Image => Self::Image { file_path: path("Image source path is missing")?, fit, mirror },
            CameraSourceKind::Video => Self::Video { file_path: path("Video source path is missing")?, fit, mirror },
            CameraSourceKind::Webcam => Self::Webcam { device_id: source.webcam_id.clone(), fit, mirror },
        })
    }
}

impl IosCameraRuntimeSnapshot {
    /// The producer lifecycle as the public tool contract. A provider overrides `state` with
    /// pending until the guest hook handshake proves the current app process uses the frame.
    pub fn tool_snapshot(
        &self,
        state: Option<CameraRuntimeState>,
        application_id: Option<String>,
        process_id: Option<i64>,
    ) -> TrailResult<CameraRuntimeSnapshot> {
        let state = state.unwrap_or(match self.phase {
            IosCameraRuntimePhase::Off => CameraRuntimeState::Off,
            IosCameraRuntimePhase::Prepared | IosCameraRuntimePhase::Released => CameraRuntimeState::Pending,
            IosCameraRuntimePhase::Standby | IosCameraRuntimePhase::Running => CameraRuntimeState::Active,
            IosCameraRuntimePhase::Failed => CameraRuntimeState::Failed,
        });
        let source = self.source.as_ref().map(IosCameraRuntimeSource::tool_value).transpose()?;
        let mut snapshot = CameraRuntimeSnapshot::new(state);
        if state == CameraRuntimeState::Active {
            snapshot.active_source = source;
        } else if matches!(state, CameraRuntimeState::Pending | CameraRuntimeState::Failed) {
            snapshot.pending_source = source;
        }
        snapshot.application_id = application_id;
        snapshot.process_id = process_id;
        snapshot.diagnostic = self
            .diagnostic
            .as_ref()
            .map(|message| SafeDiagnostic::new("ios_camera_runtime", message.as_str(), Vec::new()));
        Ok(snapshot)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn transaction_report(
        &self,
        operation: CameraMutationOperation,
        previous: CameraRuntimeSnapshot,
        state: Option<CameraRuntimeState>,
        application_id: Option<String>,
        process_id: Option<i64>,
        disposition: CameraTransactionDisposition,
        failure: Option<SafeDiagnostic>,
        rollback_failure: Option<SafeDiagnostic>,
    ) -> TrailResult<CameraTransactionReport> {
        Ok(CameraTransactionReport {
            operation,
            disposition,
            previous,
            current: self.tool_snapshot(state, application_id, process_id)?,
            failure,
            rollback_failure,
        })
    }
}
