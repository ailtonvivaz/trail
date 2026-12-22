use trail_args::{Arg, Parsing, arg_enum, arguments};

use crate::*;

arg_enum! {
    pub enum ObserveTopicArgument {
        Devices = "devices",
        Sessions = "sessions",
        ApplicationContext = "applicationContext",
        Permissions = "permissions",
        Camera = "camera",
        Microphone = "microphone",
        LocationTrip = "locationTrip",
        LocationTripPath = "locationTripPath",
        DeviceDrivers = "deviceDrivers",
        ScreenReader = "screenReader",
        ScreenReaderCursor = "screenReaderCursor",
        ScreenReaderSpeech = "screenReaderSpeech",
        NetworkCondition = "networkCondition",
        HostCameras = "hostCameras",
        ScreenGeometry = "screenGeometry",
        Location = "location",
        LocationPlaces = "locationPlaces",
        DeepLinks = "deepLinks",
        MicrophonePresets = "microphonePresets",
        MicrophoneInputLevel = "microphoneInputLevel",
        MicrophoneDriver = "microphoneDriver",
        AppDataSources = "appDataSources",
        AppDataContent = "appDataContent",
        AppDataTable = "appDataTable",
        Perception = "perception",
        AccessibilityTree = "accessibilityTree",
        ScreenGate = "screenGate",
        Fold = "fold",
        Performance = "performance",
        SimulatorServices = "simulatorServices",
        AccessibilitySettings = "accessibilitySettings",
        ReactNative = "reactNative",
        NetworkTraffic = "networkTraffic",
        BiometricEnrollment = "biometricEnrollment",
        Captures = "captures",
        DeviceArt = "deviceArt",
        QuitSettings = "quitSettings",
        PlatformSetup = "platformSetup",
        HostReadiness = "hostReadiness",
        Toolsets = "toolsets",
        NetworkSharing = "networkSharing",
        CommandLink = "commandLink",
        Applications = "applications",
        Regional = "regional",
        RotationLock = "rotationLock",
        DevicePairings = "devicePairings",
        Crashes = "crashes",
    }
}

arg_enum! {
    pub enum AccessibilitySettingsReadMode {
        Fast = "fast",
        Full = "full",
    }
}

arguments! {
    /// `trail observe <topic>`: the daemon's multiplexed observation channel (`GET /v0/observations`),
    /// the same one the desktop reads. The client reconnects and resubscribes by itself, so this command
    /// never retries: it prints what the stream yields until it is interrupted (or `--once`).
    pub struct ObserveCommand {
        topic: ObserveTopicArgument = Arg::argument().help("Topic: devices, sessions, applicationContext, permissions, camera, microphone, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("Application bundle identifier (permissions, deepLinks, microphonePresets, App Data, perception and reactNative need it; accessibilityTree, performance and simulatorServices take it)."),
        input: Option<String> = Arg::option().help("The Mac's input id from trail microphone get (microphoneInputLevel only; its default input without it)."),
        source: Option<String> = Arg::option().help("App Data source id (appDataContent and appDataTable only)."),
        table: Option<String> = Arg::option().help("App Data table name (appDataTable only)."),
        interval_ms: Option<i64> = Arg::option().help("The daemon's pause between reads in milliseconds, 250 to 2000 (perception and accessibilityTree only; default 250)."),
        detail: Option<AccessibilityTreeDetail> = Arg::option().help("standard (default) or full (accessibilityTree only)."),
        include: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Layers to keep beside the lean default: keyboard, offscreen, system (accessibilityTree only)."),
        pid: Option<i64> = Arg::option().help("Positive process ID (performance only)."),
        mode: Option<AccessibilitySettingsReadMode> = Arg::option().help("fast or full (default) (accessibilitySettings only)."),
        json: bool = Arg::flag().help("Emit one NDJSON object per message instead of one text line."),
        once: bool = Arg::flag().help("Print the current value and exit (state topics only)."),
    }
}

impl ObserveCommand {
    pub fn command() -> Command {
        Command::new("observe")
            .about("Follow a daemon state or event topic: devices, sessions, applicationContext, permissions, camera, microphone, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes.")
            .discussion("State topics (every topic but crashes and screenReaderSpeech) print the current value first and then one line per change; --once prints that first value and exits. crashes and screenReaderSpeech are event topics: one line per crash created or updated, or per phrase the screen reader says, from now on. Every topic but devices, sessions, crashes, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, captures, deviceArt, devicePairings, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing and commandLink takes --device like the other device commands; permissions also needs --app (the application bundle identifier) and prints a reading: the permissions, or why there are none right now. camera prints a reading of the Camera replacement state (as trail camera health reports it) each time any client changes it; microphone prints the current input source and activity each time they change. locationTrip prints the Location trip at every step; locationTripPath prints the trip's road once per trip (its revision, point count and destination). deviceDrivers prints who uses the device (CLI, MCP, Desktop), each client present until 15 s after its last lease. screenReader prints a reading of the reader's state (as trail screen-reader status reports it) each time it is switched; screenReaderCursor prints a reading of the element under its cursor (unavailable while the reader is off). networkCondition prints a reading of the network condition of the device's current traffic (as trail network condition status reports it). hostCameras prints a reading of the Mac cameras the device's Camera can use (as trail camera host-cameras reports it). screenGeometry prints a reading of the device's screen geometry (as trail screen info reports it) on every turn or fold. location prints a reading of the device's simulated location (as trail location get reports it); locationPlaces prints the saved places. microphonePresets needs --app and prints the number of saved microphone presets for that app. microphoneInputLevel (no --device; optional --input from trail microphone get) prints the live level of one of the Mac's inputs, which stays open while it runs; it never asks for microphone access. microphoneDriver (no --device) prints Trail Microphone's status and the open simulators without sound, as trail microphone driver reports it. deepLinks needs --app and prints that application's saved Deep Links. appDataSources (--app), appDataContent (--app --source) and appDataTable (--app --source --table, first page) print readings of the application's App Data as trail app-data reports it, again whenever the app's data changes. The screen and tool topics print readings of what the matching command reports, again on every change: perception (--app, as trail snapshot) and accessibilityTree (--detail, --include, optional --app, as trail accessibility tree), both with --interval-ms (250 to 2000, the daemon's pause between reads); screenGate (the protected screen, the device lock and the biometric prompt, the three together); fold (as trail fold status); performance (optional --app or --pid, as trail performance sample, about every 1.5 s); simulatorServices (optional --app, as trail simulator services list); accessibilitySettings (--mode fast or full, as trail accessibility settings); reactNative (--app, as trail rn status); networkTraffic (as trail network traffic status); biometricEnrollment (as trail biometrics enrollment); applications (the installed applications), regional (language, region, time zone) and rotationLock (the physical Android auto-rotate setting, as trail rotation status). captures follows the gallery and the latest export (no --device). Use --json for all recent exports. devicePairings prints the Wi-Fi pairing attempts of physical devices (no --device), never the QR code or the pairing code. deviceArt prints the hardware profiles whose shell art Trail downloaded (no --device; a frame shows once its art is there). platformSetup prints what each platform needs and every setup job (no --device; as trail setup) on every change from the Desktop, the CLI or the MCP. hostReadiness prints the Doctor's host readiness (no --device; as trail doctor) on every change of the device catalog, platform setup, the adb local-network evidence or a device frame repair. quitSettings prints what quitting does (no --device; as trail quit-settings) on every change from the Desktop, the CLI or the MCP. toolsets prints the enabled MCP toolsets (no --device; as trail toolsets) on every change from the Desktop, the CLI or the MCP. networkSharing prints this Mac's network for physical devices (no --device; as trail network-sharing) on every change. commandLink prints where the terminal command link points (as trail cli status reports it, without the PATH fields; no --device) on every change in its folder. With --json every message is one NDJSON object (type value, event, dropped, resynchronized, stale or current). A stale line means the connection dropped and is being re-established.")
            .parses::<Self>()
    }
}

