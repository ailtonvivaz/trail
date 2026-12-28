//! A feature is the part of an existing Trail operation an individual engine can perform.
//! The public list, admission checks and tool reports all use the same negotiation.
use std::collections::HashSet;
use trail_runtime::{DevicePhysicalOrientation, InputKey, InputKeyModifier, MultiTouchPlan, NormalizedPoint};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Feature {
    HitTest,
    Reader,
    ReaderMove,
    ReaderActivation,
    Announcements,
    DoubleTap,
    Hold,
    Swipe,
    Drag,
    MultiTouch,
    Key,
    AppButtons,
    Edit,
    Replace,
    Back,
    Home,
    Activate,
    Relaunch,
    Shake,
    Rotate,
    Fold,
    Link,
    Clipboard,
    Location,
    Permissions,
    ResetPermissions,
    Appearance,
    TextSize,
    Display,
    Signals,
    Regional,
    Clock,
    Biometrics,
    Camera,
    CameraClear,
    CameraQr,
    Microphone,
    Performance,
    Logs,
    AppData,
    Network,
    AppConnectivity,
    Metro,
}

impl Feature {
    pub fn operations(self) -> &'static [&'static str] {
        match self {
            Self::Reader => &["get_screen_reader", "set_screen_reader", "perform_screen_reader_action"],
            Self::ReaderMove => &["perform_screen_reader_action.move"],
            Self::ReaderActivation => &["perform_screen_reader_action.activate"],
            Self::Announcements => &["get_screen_reader.announcements"],
            Self::HitTest => &["get_accessibility_tree.hit_test"],
            Self::DoubleTap => &["double_tap"],
            Self::Hold => &["long_press"],
            Self::Swipe => &["swipe", "scroll"],
            Self::Drag => &["drag"],
            Self::MultiTouch => &["pinch"],
            Self::Key => &["press_key"],
            Self::AppButtons => &["press_button.volumeUp", "press_button.volumeDown", "press_button.cameraControl"],
            Self::Edit => &["type_text"],
            Self::Replace => &["fill", "clear_text"],
            Self::Back => &["go_back"],
            Self::Home => &["go_home"],
            Self::Activate => &["launch_app.activate"],
            Self::Relaunch => &["launch_app.relaunch"],
            Self::Shake => &["shake"],
            Self::Rotate => &["rotate_device"],
            Self::Fold => &["get_fold", "set_fold"],
            Self::Link => &["open_url"],
            Self::Clipboard => &["get_clipboard", "set_clipboard"],
            Self::Location => &["get_location", "set_location", "control_location_trip"],
            Self::Permissions => &["list_permissions", "set_permission"],
            Self::ResetPermissions => &["reset_permissions"],
            Self::Appearance => &["get_accessibility_settings", "set_accessibility_settings.appearance"],
            Self::TextSize => &["get_accessibility_settings", "set_accessibility_settings.textSize"],
            Self::Display => &["get_accessibility_settings", "set_accessibility_settings.display"],
            Self::Signals => &["get_accessibility_settings", "set_accessibility_settings.signals"],
            Self::Regional => &["get_regional_settings", "set_regional_settings"],
            Self::Clock => &["get_regional_settings", "set_regional_settings.clock"],
            Self::Biometrics => &["get_biometrics", "set_biometric_enrollment", "respond_biometric_prompt"],
            Self::Camera => &["get_camera", "get_camera.runtime_health", "set_camera_source"],
            Self::CameraClear => &["set_camera_source.clear"],
            Self::CameraQr => &["set_camera_source.qr"],
            Self::Microphone => &["get_microphone"],
            Self::Performance => &["sample_performance"],
            Self::Logs => &["get_logs"],
            Self::AppData => &["get_app_data"],
            Self::Metro => &["get_react_native", "connect_react_native", "get_logs.javascript"],
            Self::AppConnectivity => {
                &["get_network_condition", "set_network_condition", "set_network_condition.offline"]
            }
            Self::Network => {
                &["get_network_traffic", "set_network_traffic", "list_network_flows", "export_network_flows"]
            }
        }
    }
}

/// Already resolved to the observed surface. The input transport never re-resolves a selector.
pub enum Gesture {
    DoubleTap(NormalizedPoint),
    Hold(NormalizedPoint, u64),
    Swipe(NormalizedPoint, NormalizedPoint, u64),
    Multi(MultiTouchPlan),
    Key(InputKey, HashSet<InputKeyModifier>),
    Home,
    Shake,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Axis {
    Portrait,
    Landscape,
}

impl Axis {
    pub fn from_orientation(orientation: DevicePhysicalOrientation) -> Option<Self> {
        match orientation {
            DevicePhysicalOrientation::Portrait => Some(Self::Portrait),
            DevicePhysicalOrientation::LandscapeRight | DevicePhysicalOrientation::LandscapeLeft => {
                Some(Self::Landscape)
            }
            _ => None,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::Portrait => "portrait",
            Self::Landscape => "landscape",
        }
    }
}
