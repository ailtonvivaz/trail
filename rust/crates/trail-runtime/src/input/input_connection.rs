//! What a Session connection offers to act on the screen.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};

use super::{
    ElementGrounding, HardwareButton, HardwareButtonPhase, InteractivePointerEvent,
    PlatformActionResult, PlatformInputActionRequest,
};
use crate::session::DeviceSessionConnection;

#[async_trait]
pub trait InputConnection: DeviceSessionConnection {
    /// Who resolves an element-scoped action. `Runtime` asks the Runtime to ground the query
    /// against the Perception snapshot and pass the result in
    /// `PlatformInputActionRequest::grounding`.
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Platform
    }

    async fn perform_input(
        &self,
        request: PlatformInputActionRequest,
    ) -> Result<PlatformActionResult, TrailError>;

    async fn perform_interactive_pointer(
        &self,
        _event: InteractivePointerEvent,
    ) -> Result<(), TrailError> {
        Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Interactive pointer input is unavailable for this device provider.",
        )
        .detail("capability", "interactivePointer"))
    }

    /// One edge of a hardware button a person holds live. The caller owns the hold.
    async fn perform_hardware_button(
        &self,
        button: HardwareButton,
        _phase: HardwareButtonPhase,
    ) -> Result<(), TrailError> {
        Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Hardware buttons are unavailable for this device provider.",
        )
        .detail("capability", "hardwareButton")
        .detail("button", button.as_str()))
    }
}
