//! The closed sets of words the tools accept and publish. Each is defined once: the schemas list
//! `ALL` and the validators read a word with `from_raw`.

pub use trail_base::DevicePlatform;

macro_rules! closed_enum {
    ($name:ident { $($variant:ident => $raw:literal,)+ }) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord)]
        pub enum $name {
            $($variant,)+
        }

        impl $name {
            pub const ALL: &'static [$name] = &[$($name::$variant,)+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $($name::$variant => $raw,)+
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|value| value.as_str() == raw)
            }
        }

        impl crate::values::Closed for $name {
            fn words() -> Vec<&'static str> {
                Self::ALL.iter().map(|value| value.as_str()).collect()
            }

            fn read(raw: &str) -> Option<Self> {
                Self::from_raw(raw)
            }
        }
    };
}

/// A closed set of words.
pub trait Closed: Sized + Copy {
    fn words() -> Vec<&'static str>;
    fn read(raw: &str) -> Option<Self>;
}

/// The words of a closed set, in declaration order.
pub fn values<T: Closed>() -> Vec<&'static str> {
    T::words()
}

/// The client's models are closed sets too.
impl<T: trail_client_models::WireEnum> Closed for T {
    fn words() -> Vec<&'static str> {
        T::words()
    }

    fn read(raw: &str) -> Option<Self> {
        T::from_word(raw)
    }
}

closed_enum!(AccessibilityElementRole {
    Application => "application",
    Window => "window",
    Group => "group",
    Button => "button",
    Link => "link",
    Text => "text",
    TextField => "textField",
    SearchField => "searchField",
    Image => "image",
    Switch => "switch",
    Checkbox => "checkbox",
    RadioButton => "radioButton",
    Slider => "slider",
    Picker => "picker",
    ProgressIndicator => "progressIndicator",
    List => "list",
    Cell => "cell",
    Tab => "tab",
    TabBar => "tabBar",
    ScrollView => "scrollView",
    WebView => "webView",
    Keyboard => "keyboard",
    Key => "key",
    Other => "other",
});

closed_enum!(AccessibilitySettingsReadMode {
    Fast => "fast",
    Full => "full",
});

closed_enum!(AccessibilityTreeDetail {
    Standard => "standard",
    Full => "full",
});

closed_enum!(AccessibilityTreeLayer {
    Keyboard => "keyboard",
    Offscreen => "offscreen",
    System => "system",
});

closed_enum!(AppDataSourceKind {
    UserDefaults => "userDefaults",
    AsyncStorage => "asyncStorage",
    Sqlite => "sqlite",
    Room => "room",
    CoreData => "coreData",
    Mmkv => "mmkv",
    File => "file",
});

closed_enum!(AppOperation {
    List => "list",
    Context => "context",
    Select => "select",
    Install => "install",
    Uninstall => "uninstall",
    Launch => "launch",
    Activate => "activate",
    Terminate => "terminate",
    Reset => "reset",
    ClearData => "clear_data",
    OpenURL => "open_url",
    Icon => "icon",
    Info => "info",
    Export => "export",
});

closed_enum!(ApplicationBuildType {
    Debug => "debug",
    Profile => "profile",
    Release => "release",
});

closed_enum!(ApplicationContextSurface {
    Application => "application",
    Home => "home",
    SystemUI => "system-ui",
    Unknown => "unknown",
});

closed_enum!(ApplicationDataAccess {
    Full => "full",
    Documents => "documents",
    None => "none",
});

closed_enum!(ApplicationDistribution {
    Development => "development",
    AdHoc => "adHoc",
    Enterprise => "enterprise",
    Store => "store",
    System => "system",
    Unknown => "unknown",
});

closed_enum!(ApplicationIconUnavailableReason {
    ApplicationNotInstalled => "application_not_installed",
    IconNotDeclared => "icon_not_declared",
    IconAssetMissing => "icon_asset_missing",
    IconAssetUnreadable => "icon_asset_unreadable",
    InvalidImage => "invalid_image",
    UnsupportedMediaType => "unsupported_media_type",
    PayloadTooLarge => "payload_too_large",
    ProviderUnavailable => "provider_unavailable",
});

closed_enum!(ApplicationPresence {
    Foreground => "foreground",
    Visible => "visible",
    Obscured => "obscured",
    Background => "background",
    NotRunning => "not-running",
    Unknown => "unknown",
});

closed_enum!(BiometricModality {
    Face => "face",
    Fingerprint => "fingerprint",
    Iris => "iris",
    Unknown => "unknown",
    None => "none",
});

closed_enum!(BiometricPromptPurpose {
    Authentication => "authentication",
    Enrollment => "enrollment",
});

closed_enum!(CameraAppCaptureState {
    Waiting => "waiting",
    Streaming => "streaming",
    Closed => "closed",
});

closed_enum!(CameraPreviewFormat {
    Png => "png",
    Jpeg => "jpeg",
});

closed_enum!(CameraRuntimeState {
    Off => "off",
    Pending => "pending",
    Active => "active",
    Failed => "failed",
});

closed_enum!(CameraSourceFit {
    Contain => "contain",
    Cover => "cover",
});

closed_enum!(CameraSourceKind {
    Image => "image",
    Video => "video",
    Webcam => "webcam",
    Pattern => "pattern",
    Blue => "blue",
    Red => "red",
});

closed_enum!(DeviceBriefState {
    On => "on",
    Off => "off",
    Transitioning => "transitioning",
    Unavailable => "unavailable",
    Unknown => "unknown",
});

closed_enum!(DeviceBriefTransport {
    Usb => "usb",
    Wifi => "wifi",
});

closed_enum!(DeviceBriefUse {
    Free => "free",
    ThisTrail => "thisTrail",
    OtherTrail => "otherTrail",
});

closed_enum!(DeviceLockState {
    Locked => "locked",
    Unlocking => "unlocking",
    Unlocked => "unlocked",
});

closed_enum!(DeviceModelFormat {
    Usdz => "usdz",
    AndroidFoldArt => "androidFoldArt",
});

closed_enum!(DeviceModelKind {
    Foldable3d => "foldable3d",
});

closed_enum!(DevicePhysicalOrientation {
    Portrait => "portrait",
    PortraitUpsideDown => "portraitUpsideDown",
    LandscapeLeft => "landscapeLeft",
    LandscapeRight => "landscapeRight",
    FaceUp => "faceUp",
    FaceDown => "faceDown",
    Unknown => "unknown",
});

closed_enum!(DevicePose {
    Closed => "closed",
    Tent => "tent",
    Laptop => "laptop",
    Book => "book",
    Open => "open",
});

closed_enum!(DevicePosture {
    Folded => "folded",
    Unfolded => "unfolded",
});

closed_enum!(DeviceShellFrameState {
    Available => "available",
    FrameDisabled => "frameDisabled",
    SkinNotDeclared => "skinNotDeclared",
    SkinPathMissing => "skinPathMissing",
    NoHardwareProfile => "noHardwareProfile",
    ConfigUnreadable => "configUnreadable",
});

closed_enum!(DeviceShellFrameUnrepairableReason {
    SkinNotOnThisMac => "skinNotOnThisMac",
    NoHardwareProfile => "noHardwareProfile",
    ConfigUnreadable => "configUnreadable",
});

closed_enum!(DeviceUsageState {
    Free => "free",
    Opening => "opening",
    InUse => "inUse",
    Reconnecting => "reconnecting",
    Failed => "failed",
});

closed_enum!(ElementMatchKind {
    Exact => "exact",
    Tolerant => "tolerant",
});

closed_enum!(ElementWaitState {
    NotFound => "notFound",
    Ambiguous => "ambiguous",
    Offscreen => "offscreen",
    Disabled => "disabled",
    Moving => "moving",
    Covered => "covered",
    SystemOverlay => "systemOverlay",
    TextMismatch => "textMismatch",
    Present => "present",
    Actionable => "actionable",
});

closed_enum!(ElementWaitUntil {
    Appears => "appears",
    Disappears => "disappears",
    Actionable => "actionable",
    HasText => "hasText",
});

closed_enum!(HardwareButton {
    VolumeUp => "volumeUp",
    VolumeDown => "volumeDown",
    Power => "power",
    Action => "action",
    CameraControl => "cameraControl",
});

closed_enum!(HostCameraAuthorizationState {
    Authorized => "authorized",
    Denied => "denied",
    Restricted => "restricted",
    NotDetermined => "not-determined",
    NotApplicable => "not-applicable",
});

closed_enum!(HostCameraKind {
    BuiltIn => "built-in",
    External => "external",
    Continuity => "continuity",
    DeskView => "desk-view",
    Virtual => "virtual",
    Unknown => "unknown",
});

closed_enum!(HostPlatformSetupReason {
    XcodeNotInstalled => "xcode_not_installed",
    XcodeUnsupported => "xcode_unsupported",
    MacOSUnsupported => "macos_unsupported",
    AndroidSDKNotFound => "android_sdk_not_found",
});

closed_enum!(InputKey {
    Return => "return",
    DeleteBackward => "deleteBackward",
    Tab => "tab",
    Escape => "escape",
    Space => "space",
    ArrowUp => "arrowUp",
    ArrowDown => "arrowDown",
    ArrowLeft => "arrowLeft",
    ArrowRight => "arrowRight",
});

closed_enum!(InputKeyModifier {
    Shift => "shift",
    Control => "control",
    Option => "option",
    Command => "command",
});

closed_enum!(InputOutcome {
    Performed => "performed",
});

closed_enum!(LocationAppliedProvenance {
    Direct => "direct",
    Trip => "trip",
});

closed_enum!(LocationTravelMode {
    Walk => "walk",
    Run => "run",
    Bike => "bike",
    Car => "car",
});

closed_enum!(LocationTripFailureReason {
    NoRoute => "noRoute",
    PlaceNotFound => "placeNotFound",
    OriginUnknown => "originUnknown",
    GeoUnavailable => "geoUnavailable",
    Device => "device",
});

closed_enum!(LogBackfillScope {
    Device => "device",
    Application => "application",
});

closed_enum!(LogSeverity {
    Critical => "critical",
    Error => "error",
    Warning => "warning",
    Notice => "notice",
    Info => "info",
    Debug => "debug",
    Trace => "trace",
    Unknown => "unknown",
});

closed_enum!(LogSource {
    System => "system",
    Javascript => "javascript",
});

closed_enum!(NetworkBodyDirection {
    Request => "request",
    Response => "response",
});

closed_enum!(NetworkConditionProfile {
    Unlimited => "unlimited",
    Wifi => "wifi",
    FourG => "4g",
    ThreeG => "3g",
    Edge => "edge",
    Offline => "offline",
    Custom => "custom",
});

closed_enum!(NetworkEventKind {
    Request => "request",
    Response => "response",
    Timing => "timing",
    Error => "error",
});

closed_enum!(NetworkFailureKind {
    Dns => "dns",
    Connection => "connection",
    Tls => "tls",
    Timeout => "timeout",
    Cancelled => "cancelled",
    Proxy => "proxy",
    Unknown => "unknown",
});

closed_enum!(NetworkFailureStage {
    Request => "request",
    Response => "response",
    Connect => "connect",
    Tls => "tls",
    Proxy => "proxy",
    Unknown => "unknown",
});

closed_enum!(NetworkFlowQueryOperation {
    List => "list",
    Detail => "detail",
    Schema => "schema",
});

closed_enum!(NetworkTrafficLifecycle {
    Off => "off",
    Starting => "starting",
    Intercepting => "intercepting",
    ReattachRequired => "reattach-required",
    Stopping => "stopping",
    Failed => "failed",
});

closed_enum!(NetworkTrafficSource {
    Proxy => "proxy",
    Javascript => "javascript",
    Instance => "instance",
});

closed_enum!(AccessibilityOperation {
    Tree => "tree",
    HitTest => "hit_test",
    Settings => "settings",
    ApplySetting => "apply_setting",
    RestoreSettings => "restore_settings",
    RestartService => "restart_service",
});

closed_enum!(PairDisplay {
    Image => "image",
    Desktop => "desktop",
});

closed_enum!(PerceptionClippedField {
    PlatformRole => "platformRole",
    Label => "label",
    Title => "title",
    Value => "value",
    Placeholder => "placeholder",
});

closed_enum!(PerceptionFormat {
    Compact => "compact",
    Full => "full",
});

closed_enum!(PerceptionLayer {
    Keyboard => "keyboard",
    Offscreen => "offscreen",
});

closed_enum!(PerceptionOffscreenSide {
    Above => "above",
    Below => "below",
    Left => "left",
    Right => "right",
});

closed_enum!(PerceptionQuality {
    Complete => "complete",
    Truncated => "truncated",
});

closed_enum!(PerceptionReadiness {
    Ready => "ready",
    Loading => "loading",
    Blank => "blank",
    Transitioning => "transitioning",
});

closed_enum!(PerceptionRole {
    Application => "application",
    Window => "window",
    Button => "button",
    Text => "text",
    TextField => "textField",
    SecureTextField => "secureTextField",
    TextArea => "textArea",
    Switch => "switch",
    Slider => "slider",
    Link => "link",
    Image => "image",
    List => "list",
    ListItem => "listItem",
    ScrollView => "scrollView",
    NavigationBar => "navigationBar",
    TabBar => "tabBar",
    Tab => "tab",
    SearchField => "searchField",
    Picker => "picker",
    ProgressIndicator => "progressIndicator",
    Keyboard => "keyboard",
    Key => "key",
    Menu => "menu",
    MenuItem => "menuItem",
    Other => "other",
});

closed_enum!(PermissionKind {
    Location => "location",
    Camera => "camera",
    Microphone => "microphone",
    Photos => "photos",
    Contacts => "contacts",
    Calendar => "calendar",
    Reminders => "reminders",
    Motion => "motion",
    MediaLibrary => "media-library",
    Siri => "siri",
    Notifications => "notifications",
    Tracking => "tracking",
    Bluetooth => "bluetooth",
    SpeechRecognition => "speech-recognition",
    FaceID => "faceid",
    Health => "health",
    LocalNetwork => "local-network",
    Phone => "phone",
    Sms => "sms",
    Storage => "storage",
    Sensors => "sensors",
    NearbyDevices => "nearby-devices",
    Unknown => "unknown",
});

closed_enum!(PermissionStatus {
    NotDetermined => "not_determined",
    Denied => "denied",
    Granted => "granted",
    GrantedWhileUsing => "granted_while_using",
    GrantedAlways => "granted_always",
    GrantedLimited => "granted_limited",
    GrantedApproximate => "granted_approximate",
    Mixed => "mixed",
    Unknown => "unknown",
});

closed_enum!(PhysicalDevicePairingMethod {
    Qr => "qr",
    Code => "code",
});

closed_enum!(PhysicalDevicePairingState {
    WaitingForScan => "waitingForScan",
    Discovering => "discovering",
    Pairing => "pairing",
    Paired => "paired",
    Connecting => "connecting",
    Connected => "connected",
    PairedNotConnected => "pairedNotConnected",
    Failed => "failed",
    Cancelled => "cancelled",
    Expired => "expired",
});

closed_enum!(ProtectedScreenCredential {
    Pin => "pin",
    Password => "password",
    Pattern => "pattern",
    Swipe => "swipe",
});

closed_enum!(ProtectedScreenKind {
    LockScreen => "lockScreen",
    CredentialConfirmation => "credentialConfirmation",
    BiometricPrompt => "biometricPrompt",
    Application => "application",
});

closed_enum!(ReactNativeInspectionState {
    Connected => "connected",
    NoMetro => "noMetro",
    TargetNotFound => "targetNotFound",
    AmbiguousTarget => "ambiguousTarget",
    Displaced => "displaced",
});

closed_enum!(ReadinessCheckStatus {
    Passed => "passed",
    Attention => "attention",
    Blocked => "blocked",
    Unknown => "unknown",
});

closed_enum!(ScreenImageResolution {
    Default => "default",
    Native => "native",
});

closed_enum!(ScreenOrientation {
    Portrait => "portrait",
    Landscape => "landscape",
    Unknown => "unknown",
});

closed_enum!(ScreenReaderCommand {
    Next => "next",
    Previous => "previous",
    First => "first",
    Last => "last",
    Activate => "activate",
    LongPress => "longPress",
    RotorNext => "rotorNext",
    RotorPrevious => "rotorPrevious",
    RotorDown => "rotorDown",
    RotorUp => "rotorUp",
    ScrollUp => "scrollUp",
    ScrollDown => "scrollDown",
    ScrollLeft => "scrollLeft",
    ScrollRight => "scrollRight",
    Escape => "escape",
    MagicTap => "magicTap",
});

closed_enum!(ScreenReaderCommandEffect {
    FocusMoved => "focusMoved",
    ScreenChanged => "screenChanged",
    Spoke => "spoke",
    None => "none",
});

closed_enum!(ScreenReaderKind {
    VoiceOver => "voiceOver",
    TalkBack => "talkBack",
    Simulated => "simulated",
});

closed_enum!(ScreenReaderReadKind {
    Cursor => "cursor",
    Speech => "speech",
    Announcements => "announcements",
});

closed_enum!(ScreenReaderSpeechRateScale {
    Percent => "percent",
    Multiplier => "multiplier",
});

closed_enum!(ScreenReaderUtteranceOrigin {
    Element => "element",
    Announcement => "announcement",
    System => "system",
});

closed_enum!(ScreenReaderVariant {
    Google => "google",
    Samsung => "samsung",
});

closed_enum!(ScrollDirection {
    Auto => "auto",
    Up => "up",
    Down => "down",
    Left => "left",
    Right => "right",
});

closed_enum!(SynchronizationMode {
    Dispatch => "dispatch",
    Change => "change",
    Settled => "settled",
    Element => "element",
});

closed_enum!(SynchronizationSignal {
    Semantic => "semantic",
    Visual => "visual",
    SemanticAndVisual => "semanticAndVisual",
});

closed_enum!(SynchronizationTerminal {
    Changed => "changed",
    Settled => "settled",
    Satisfied => "satisfied",
    TimedOut => "timedOut",
    Failed => "failed",
});

closed_enum!(ToolCapabilityID {
    Logs => "logs",
    Performance => "performance",
    Accessibility => "accessibility",
    Location => "location",
    Permissions => "permissions",
    Biometrics => "biometrics",
    Clipboard => "clipboard",
    AppData => "appData",
    Network => "network",
    Camera => "camera",
    ScreenReader => "screenReader",
    Regional => "regional",
    Microphone => "microphone",
});

closed_enum!(TrailClientErrorCode {
    InvalidArgument => "invalid_argument",
    Unauthenticated => "unauthenticated",
    Forbidden => "forbidden",
    ProtocolMismatch => "protocol_mismatch",
    DaemonUnavailable => "daemon_unavailable",
    HostTransportUnavailable => "host_transport_unavailable",
    DeviceNotFound => "device_not_found",
    DeviceAmbiguous => "device_ambiguous",
    DeviceNotReady => "device_not_ready",
    DeviceChanged => "device_changed",
    DeviceIdentityConflict => "device_identity_conflict",
    CapabilityUnavailable => "capability_unavailable",
    ApplicationNotForeground => "application_not_foreground",
    ApplicationContextChanged => "application_context_changed",
    ApplicationNotRunning => "application_not_running",
    ApplicationNotInstalled => "application_not_installed",
    ApplicationCrashed => "application_crashed",
    ApplicationNotResponding => "application_not_responding",
    TargetNotFound => "target_not_found",
    TargetAmbiguous => "target_ambiguous",
    TargetNotActionable => "target_not_actionable",
    InputUnsupported => "input_unsupported",
    ActionOutcomeUnknown => "action_outcome_unknown",
    SystemOverlayPresent => "system_overlay_present",
    RunnerBuildFailed => "runner_build_failed",
    RunnerInstallFailed => "runner_install_failed",
    RunnerUnavailable => "runner_unavailable",
    RunnerIncompatible => "runner_incompatible",
    UnsupportedCaptureFormat => "unsupported_capture_format",
    SimulatorFeatureDisabled => "simulator_feature_disabled",
    ScreenReaderStateMismatch => "screen_reader_state_mismatch",
    ClaimConflict => "claim_conflict",
    DeviceControlConflict => "device_control_conflict",
    DeviceInUse => "device_in_use",
    DeviceInUseByThisTrail => "device_in_use_by_this_trail",
    ConfirmationRequired => "confirmation_required",
    LicenseRequired => "license_required",
    SessionStale => "session_stale",
    ObservationStale => "observation_stale",
    ScrollContainerNotFound => "scroll_container_not_found",
    Cancelled => "cancelled",
    Timeout => "timeout",
    Internal => "internal",
});

closed_enum!(TrailClientKind {
    Cli => "cli",
    Desktop => "desktop",
    Mcp => "mcp",
    Remote => "remote",
    Test => "test",
    Unknown => "unknown",
    Daemon => "daemon",
});

closed_enum!(TrailCommandLinkAction {
    Install => "install",
    Replace => "replace",
    Remove => "remove",
});

closed_enum!(TrailCommandLinkStatusState {
    Absent => "absent",
    PointsHere => "points_here",
    PointsToAnotherTrail => "points_to_another_trail",
    NotTrails => "not_trails",
});

closed_enum!(TrailInstallationChannel {
    Homebrew => "homebrew",
    App => "app",
    Standalone => "standalone",
});

closed_enum!(TrailQuitDevicesPolicy {
    Ask => "ask",
    ShutDown => "shutDown",
    KeepRunning => "keepRunning",
});

closed_enum!(TrailSystemAudioPermission {
    Granted => "granted",
    Denied => "denied",
    NotDetermined => "notDetermined",
});

closed_enum!(TrailToolset {
    Basic => "basic",
    Device => "device",
    Inspector => "inspector",
    ScreenReader => "screen-reader",
    LocationCamera => "location-camera",
    Network => "network",
    Logs => "logs",
    Capture => "capture",
    Advanced => "advanced",
});

closed_enum!(VisualAccessibilityMode {
    Normal => "normal",
    Blurred => "blurred",
    Protan => "protan",
    Deutan => "deutan",
    Tritan => "tritan",
    Grayscale => "grayscale",
});
