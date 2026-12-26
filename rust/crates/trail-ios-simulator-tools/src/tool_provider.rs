//! The provider as the toolbox sees it: its catalog and the domains it serves.

use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataChangeObserving, AppDataToolProvider, LogsToolProvider, PerformanceToolProvider};
use trail_ios_diagnostics::IosSimulatorDiagnosticsProvider;
use trail_ios_hooks::{ios_simulator_camera_capability, ios_simulator_network_capability};
use trail_location::LocationToolProvider;
use trail_react_native::ReactNativeToolProvider;
use trail_tools::{
    AccessibilitySettingsChangeObserving, AccessibilityToolProvider, BiometricEnrollmentChangeObserving,
    BiometricsToolProvider, CameraHealthChangeObserving, CameraToolProvider, ClipboardToolProvider,
    NetworkToolProvider, PermissionsChangeObserving, PermissionsToolProvider, RegionalToolProvider,
    ScreenReaderSpeechChangeObserving, ScreenReaderToolProvider, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolProvider, ToolSessionContext,
};

use crate::provider::{IosSimulatorToolsProvider, PROVIDER_ID};
use crate::screen_reader::screen_reader_availability;

impl Capabilities for IosSimulatorToolsProvider {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn AppDataToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn AppDataChangeObserving<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn PerformanceToolProvider<ToolSessionContext>>(|| Arc::new(self.diagnostics.clone()));
        request.offer::<dyn NetworkToolProvider>(|| Arc::new(self.network.clone()));
        request.offer::<dyn CameraToolProvider>(|| Arc::new(self.camera.clone()));
        request.offer::<dyn CameraHealthChangeObserving>(|| Arc::new(self.camera.clone()));
        request.offer::<dyn ReactNativeToolProvider>(|| Arc::new(self.react_native.clone()));
        request.offer::<dyn AccessibilityToolProvider>(|| self.clone());
        request.offer::<dyn AccessibilitySettingsChangeObserving>(|| self.clone());
        request.offer::<dyn LocationToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsToolProvider>(|| self.clone());
        request.offer::<dyn PermissionsChangeObserving>(|| self.clone());
        request.offer::<dyn BiometricsToolProvider>(|| self.clone());
        request.offer::<dyn BiometricEnrollmentChangeObserving>(|| self.clone());
        request.offer::<dyn ClipboardToolProvider>(|| self.clone());
        request.offer::<dyn RegionalToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderToolProvider>(|| self.clone());
        request.offer::<dyn ScreenReaderSpeechChangeObserving>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for IosSimulatorToolsProvider {
    fn provider_id(&self) -> &str {
        PROVIDER_ID
    }

    fn namespace(&self) -> DeviceNamespace {
        self.namespace_of_devices()
    }

    async fn capabilities(&self, context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        let device = context.device_id();
        if device.namespace() != self.namespace_of_devices() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator Tools provider cannot serve this device namespace.",
            )
            .detail("providerId", PROVIDER_ID)
            .detail("expectedNamespace", self.namespace_of_devices().as_str())
            .detail("actualNamespace", device.namespace().as_str())
            .detail("deviceId", device.as_str())
            .detail("sessionId", context.session_id()));
        }
        Ok(catalog(self.hooks.hook_binary_is_available().await))
    }
}

fn ready(id: ToolCapabilityId, operations: &[&str]) -> ToolCapabilityAvailability {
    let operations = operations
        .iter()
        .map(|operation| ToolOperationAvailability::new(*operation, ToolCapabilityStatus::Ready, None))
        .collect();
    ToolCapabilityAvailability::new(id, ToolCapabilityStatus::Ready, operations, None)
}

/// Discovery describes only capabilities backed by code in this build.
fn catalog(hooks_ready: bool) -> Vec<ToolCapabilityAvailability> {
    let mut catalog = IosSimulatorDiagnosticsProvider::capabilities().to_vec();
    catalog.extend([
        ready(
            ToolCapabilityId::Accessibility,
            &["hitTest", "settings.read", "settings.restore", "settings.set", "tree"],
        ),
        ready(ToolCapabilityId::Location, &["clear", "current", "set"]),
        ready(ToolCapabilityId::Permissions, &["list", "reset", "set"]),
        ready(
            ToolCapabilityId::Biometrics,
            &["detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment"],
        ),
        ready(ToolCapabilityId::Clipboard, &["read", "write"]),
        ios_simulator_network_capability(hooks_ready),
        ios_simulator_camera_capability(hooks_ready),
        ready(ToolCapabilityId::Regional, &["get", "set"]),
        screen_reader_availability(),
    ]);
    catalog
}
