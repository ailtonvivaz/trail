//! The topics of the contract, so an iOS device answers for every one of them.

/// How a topic of `x-trail-topics` behaves.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ContractTopic {
    pub name: &'static str,
    /// Events in order, instead of the current value.
    pub is_flow: bool,
    /// Observed per device.
    pub is_device: bool,
}

pub fn contract_topic(name: &str) -> Option<&'static ContractTopic> {
    TOPICS.iter().find(|topic| topic.name == name)
}

const fn device(name: &'static str) -> ContractTopic {
    ContractTopic { name, is_flow: false, is_device: true }
}

const fn global(name: &'static str) -> ContractTopic {
    ContractTopic { name, is_flow: false, is_device: false }
}

/// In the contract's order.
pub const TOPICS: &[ContractTopic] = &[
    global("devices"),
    global("sessions"),
    device("applicationContext"),
    ContractTopic { name: "crashes", is_flow: true, is_device: false },
    device("perception"),
    device("accessibilityTree"),
    device("screenGate"),
    device("fold"),
    device("performance"),
    device("simulatorServices"),
    device("accessibilitySettings"),
    device("reactNative"),
    device("networkTraffic"),
    device("biometricEnrollment"),
    global("captures"),
    device("applications"),
    device("regional"),
    device("rotationLock"),
    global("remoteAccess"),
    global("devicePairings"),
    global("adbLocalNetworkBlocked"),
    global("physicalDevicePreferences"),
    global("adbServerRestartOffered"),
    device("screenReader"),
    device("screenReaderCursor"),
    ContractTopic { name: "screenReaderSpeech", is_flow: true, is_device: true },
    device("networkCondition"),
    device("hostCameras"),
    device("screenGeometry"),
    device("location"),
    global("locationPlaces"),
    global("deepLinks"),
    device("appDataSources"),
    device("appDataContent"),
    device("appDataTable"),
    device("permissions"),
    global("microphonePresets"),
    global("microphoneInputLevel"),
    global("microphoneDriver"),
    device("microphone"),
    device("soundOutput"),
    device("camera"),
    device("locationTrip"),
    device("locationTripPath"),
    device("scenarioRun"),
    device("deviceDrivers"),
    global("deviceArt"),
    global("quitSettings"),
    global("captureSettings"),
    global("instances"),
    global("platformSetup"),
    global("hostReadiness"),
    global("toolsets"),
    global("networkSharing"),
    global("webMirror"),
    global("commandLink"),
];
