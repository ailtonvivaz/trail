//! The hooks injected into iOS Simulator apps and what rides on them: network capture, the
//! simulated camera and the React Native dev server.
#![cfg(target_os = "macos")]

mod camera_diagnostics;
mod camera_frame_arena;
mod camera_frame_composer;
mod camera_frame_inspector;
mod camera_frame_producer;
mod camera_host_catalog;
mod camera_registry;
mod camera_registry_source;
mod camera_runtime;
mod camera_runtime_error;
mod camera_runtime_source;
mod camera_selection_store;
mod camera_tool;
mod camera_watchers;
mod camera_webcam_producer;
mod files;
#[cfg(test)]
#[path = "tests/hook_contracts.rs"]
mod hook_contracts;
mod hooks_coordinator;
mod hooks_environment;
mod hooks_library_builder;
mod hooks_operations;
mod hooks_ownership;
mod hooks_paths;
mod hooks_records;
mod hooks_transaction;
mod host_process;
mod native;
mod network_tool;
mod react_native_tool;
#[cfg(test)]
#[path = "tests/support.rs"]
mod test_support;

use trail_device::{DiagnosticField, SafeDiagnostic};
use trail_logging::{Area, Logger};
use trail_tools::ToolCapabilityId;

pub use camera_frame_arena::{CameraArenaError, CameraArenaFrame, CameraFrameArena, CameraFrameHeader};
pub use camera_frame_composer::{
    CameraCompositionError, CameraFrameComposer, CameraFrameFit, CameraPixelGeometry, CameraPixelRect,
    ComposedCameraFrame,
};
pub use camera_frame_inspector::CameraFrameInspectorError;
pub use camera_frame_producer::{CameraFrameProducing, CameraImageProducer, CameraProducerHealth, CameraVideoProducer};
pub use camera_host_catalog::{
    CameraHostAuthorization, CameraHostCatalog, CameraHostDevice, CameraHostDeviceKind, SystemHostCameraInventory,
};
pub use camera_registry::IosSimulatorCameraRuntimeFactory;
pub use camera_runtime::{
    CameraProducerFactory, IosCameraRuntimePhase, IosCameraRuntimePreparation, IosCameraRuntimeSnapshot,
    IosSimulatorCameraRuntime,
};
pub use camera_runtime_error::IosCameraRuntimeError;
pub use camera_runtime_source::IosCameraRuntimeSource;
pub use camera_tool::{IosSimulatorCameraTool, ios_simulator_camera_capability};
pub use camera_webcam_producer::CameraWebcamProducer;
pub use hooks_coordinator::{DylibAvailability, DylibResolver, IosSimulatorHooksCoordinator, ProcessLiveness};
pub use hooks_library_builder::{HOOKS_DEPLOYMENT_TARGET, HOOKS_SOURCE_FILES, IosHooksLibraryBuilder};
pub use hooks_operations::{
    CameraHookActivation, CameraHookProbe, NetworkActivation, NetworkActivationRequest, NetworkProbe,
};
pub use hooks_paths::{HookOwnerIdentity, IosSimulatorHooksPaths};
pub use host_process::IosSimulatorHostProcess;
pub use native::image::CameraImage;
pub use network_tool::{IosSimulatorNetworkTool, ios_simulator_network_capability};
pub use react_native_tool::IosSimulatorReactNativeTool;

/// The provider id every tool of this crate answers to.
pub const IOS_SIMULATOR_TOOLS_PROVIDER_ID: &str = "ios-simulator-tools";

pub(crate) static LOG: Logger = Logger::new(Area::Ios, "hooks");

/// What a capability that needs the hooks reports while their library cannot be built.
pub(crate) fn hooks_unavailable_diagnostic(
    capability: ToolCapabilityId,
    operation: Option<&str>,
    mut fields: Vec<DiagnosticField>,
) -> SafeDiagnostic {
    fields.push(DiagnosticField::new("providerId", IOS_SIMULATOR_TOOLS_PROVIDER_ID));
    fields.push(DiagnosticField::new("capability", capability.as_str()));
    if let Some(operation) = operation {
        fields.push(DiagnosticField::new("operation", operation));
    }
    SafeDiagnostic::new(
        "ios_simulator_hooks_binary_unavailable",
        "The iOS hooks binary is not installed in the Trail cache.",
        fields,
    )
}
