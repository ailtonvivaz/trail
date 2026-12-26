//! What a person does to the device through a screen stream, besides touching it.

use trail_base::{DeviceNamespace, DevicePlatform, TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceFoldDrive;
use trail_runtime::{
    DevicePhysicalOrientation, HardwareButton, HardwareButtonPhase, InputAction, InputActionRequest,
    InputCompletionPolicy, InputCompletionPolicyFields, PhysicalInputAction, SynchronizationMode,
    SynchronizationSignal,
};

#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamInteractiveCommand {
    TypeFocused(String),
    Home,
    Back,
    AppSwitcher,
    Shake,
    /// A foldable's hinge or orientation, applied at once (live slider and rotate controls).
    FoldDrive(DeviceFoldDrive),
    /// Turns the device (any device, foldable or not).
    Orientation(DevicePhysicalOrientation),
    /// One edge of a hardware button a person holds live.
    Button(HardwareButton, HardwareButtonPhase),
}

impl ScreenStreamInteractiveCommand {
    /// The finite request one mirror command performs. Back is the platform's own Back: Android
    /// has a system Back key, delivered like Home, so it is dispatched at once. Asking it for a
    /// visual change would hold the key behind a pre-action visual baseline (on Android a host
    /// screenshot, seconds per sample) and then fail on a change that sampling missed, even
    /// behind a secure window whose prompt the key did close. iOS has no system Back: its edge
    /// swipe is best effort and must show a change to count.
    pub fn input_request(&self, namespace: DeviceNamespace) -> TrailResult<InputActionRequest> {
        let dispatch = InputCompletionPolicy::dispatch;
        let (action, completion) = match self {
            Self::TypeFocused(text) => (PhysicalInputAction::TypeFocused { text: text.clone() }, dispatch()),
            Self::Home => (PhysicalInputAction::Home, dispatch()),
            Self::Back => match namespace.platform() {
                DevicePlatform::Android => (PhysicalInputAction::Back { best_effort: false }, dispatch()),
                DevicePlatform::Ios => {
                    let mut change = InputCompletionPolicyFields::mode(SynchronizationMode::Change);
                    change.signal = Some(SynchronizationSignal::Visual);
                    (PhysicalInputAction::Back { best_effort: true }, InputCompletionPolicy::new(change)?)
                }
            },
            Self::AppSwitcher => (PhysicalInputAction::AppSwitcher, dispatch()),
            Self::Shake => (PhysicalInputAction::Shake, dispatch()),
            Self::FoldDrive(_) | Self::Orientation(_) | Self::Button(..) => {
                return Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "A fold drive, a turn or a live button edge is not a finite input action.",
                ));
            }
        };
        let action_id = uuid::Uuid::new_v4().to_string();
        InputActionRequest::new(action_id, InputAction::Physical(action), completion, false, None, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn requested(command: &ScreenStreamInteractiveCommand, namespace: DeviceNamespace) -> InputActionRequest {
        command.input_request(namespace).unwrap()
    }

    #[test]
    fn android_back_is_the_system_key_dispatched_without_a_visual_baseline() {
        let request = requested(&ScreenStreamInteractiveCommand::Back, DeviceNamespace::AndroidEmulator);
        assert_eq!(request.action, InputAction::Physical(PhysicalInputAction::Back { best_effort: false }));
        assert_eq!(request.completion, InputCompletionPolicy::dispatch());
    }

    #[test]
    fn ios_back_stays_a_best_effort_edge_swipe_that_must_show_a_visual_change() {
        let request = requested(&ScreenStreamInteractiveCommand::Back, DeviceNamespace::IosSimulator);
        assert_eq!(request.action, InputAction::Physical(PhysicalInputAction::Back { best_effort: true }));
        assert_eq!(request.completion.mode, SynchronizationMode::Change);
        assert_eq!(request.completion.signal, SynchronizationSignal::Visual);
    }

    #[test]
    fn home_app_switcher_shake_and_typing_dispatch_on_every_platform() {
        for namespace in DeviceNamespace::ALL {
            for command in [
                ScreenStreamInteractiveCommand::Home,
                ScreenStreamInteractiveCommand::AppSwitcher,
                ScreenStreamInteractiveCommand::Shake,
                ScreenStreamInteractiveCommand::TypeFocused("a".to_owned()),
            ] {
                assert_eq!(requested(&command, namespace).completion, InputCompletionPolicy::dispatch());
            }
        }
    }

    #[test]
    fn fold_drives_and_turns_are_not_input_requests() {
        let turn = ScreenStreamInteractiveCommand::Orientation(DevicePhysicalOrientation::Portrait);
        assert_eq!(turn.input_request(DeviceNamespace::AndroidEmulator).unwrap_err().code, TrailErrorCode::Internal);
    }
}
