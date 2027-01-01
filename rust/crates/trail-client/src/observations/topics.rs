//! Every topic of the channel, named and parameterized as `x-trail-topics` of
//! `Contracts/websocket.yaml` declares it.

use std::collections::BTreeMap;

use serde::Deserialize;
use serde::de::DeserializeOwned;
use trail_api as api;

use super::observed_reading::{ReadingWire, TrailObservedReading};
use super::topic::{TrailObservationTopic, decoding_error};
use crate::TrailClientResult;

type Topic<V> = TrailObservationTopic<V>;
type Reading<V> = TrailObservationTopic<TrailObservedReading<V>>;

fn none() -> BTreeMap<String, String> {
    BTreeMap::new()
}

fn parameters<const N: usize>(pairs: [(&str, &str); N]) -> BTreeMap<String, String> {
    pairs.into_iter().map(|(key, value)| (key.to_owned(), value.to_owned())).collect()
}

fn global<V: DeserializeOwned + 'static>(name: &'static str) -> Topic<V> {
    Topic::plain(name, None, none())
}

fn device<V: DeserializeOwned + 'static>(name: &'static str, device_id: &str) -> Topic<V> {
    Topic::plain(name, Some(device_id), none())
}

fn reading<V: DeserializeOwned + 'static>(name: &'static str, device_id: &str) -> Reading<V> {
    Reading::reading(name, device_id, none())
}

fn application_reading<V: DeserializeOwned + 'static>(
    name: &'static str,
    device_id: &str,
    application_id: &str,
) -> Reading<V> {
    Reading::reading(name, device_id, parameters([("applicationId", application_id)]))
}

// Devices, Sessions and what the daemon records about them.

impl Topic<api::AppInstancesResponse> {
    pub fn instances() -> Self {
        global("instances")
    }
}

impl Topic<api::DeviceListResponse> {
    /// The device catalog: every device that appears, leaves or changes state.
    pub fn devices() -> Self {
        global("devices")
    }
}

impl Topic<api::ObserveSessionsValue> {
    /// The daemon's global Runtime Session registry, without acquiring a Session lease.
    pub fn sessions() -> Self {
        global("sessions")
    }
}

impl Topic<api::ApplicationContextResponse> {
    /// The selected device's application context, latest-only.
    pub fn application_context(device_id: &str) -> Self {
        device("applicationContext", device_id)
    }
}

impl Topic<api::ObserveCrashesEvent> {
    /// Every crash of a watched device as it is created or changes, in order and never coalesced.
    pub fn crashes() -> Self {
        global("crashes")
    }
}

impl Topic<api::CaptureListResponse> {
    /// The Capture gallery, newest first: every Capture saved, video started or stopped, import
    /// and delete, from any client.
    pub fn captures() -> Self {
        global("captures")
    }
}

impl Topic<api::ObserveDeviceArtValue> {
    /// The hardware profiles whose shell art Trail downloaded: a frame request never waits for it,
    /// so a frame or a fold's 3D model that lacked the art is resolved again when its profile
    /// appears.
    pub fn device_art() -> Self {
        global("deviceArt")
    }
}

impl Topic<api::ObserveCommandLinkValue> {
    /// The `trail` command link in the user's terminal folder: every `trail cli install|remove`,
    /// Desktop action or outside change of that folder, as the daemon sees it. The `PATH` facts
    /// are each client's own, not part of the payload.
    pub fn command_link() -> Self {
        global("commandLink")
    }
}

impl Topic<api::RemoteAccessStatus> {
    /// Local remote access settings, pairing requests and clients, without codes or pairing URLs.
    pub fn remote_access() -> Self {
        Self::mapped("remoteAccess", None, none(), |status: api::RemoteAccessStatus| {
            if status.pairing_session.is_some()
                || status.pending_requests.iter().any(|request| !request.confirmation_code.is_empty())
            {
                return Err(decoding_error("remoteAccess"));
            }
            Ok(status)
        })
    }
}

impl Topic<api::PhysicalDevicePairingsResponse> {
    /// Every pairing attempt of a physical device that is running or ended in the last minute. The
    /// value carries no pairing code and no QR payload.
    pub fn device_pairings() -> Self {
        global("devicePairings")
    }
}

impl Topic<bool> {
    /// ADB's observed Local Network blockage.
    pub fn adb_local_network_blocked() -> Self {
        global("adbLocalNetworkBlocked")
    }

    /// Whether restarting the adb server from Trail would help: Local Network is blocked and the
    /// server was not started by this Trail.
    pub fn adb_server_restart_offered() -> Self {
        global("adbServerRestartOffered")
    }
}

impl Topic<api::HostReadinessResponse> {
    /// The Doctor's host readiness (what `GET /v0/doctor` returns) and every change after it.
    pub fn host_readiness() -> Self {
        global("hostReadiness")
    }
}

impl Topic<api::PhysicalDevicePreferencesResponse> {
    /// The daemon-wide settings of physical devices, whichever surface changed them.
    pub fn physical_device_preferences() -> Self {
        global("physicalDevicePreferences")
    }
}

impl Topic<api::DeviceDriversResponse> {
    pub fn device_drivers(device_id: &str) -> Self {
        device("deviceDrivers", device_id)
    }
}

impl Topic<api::ScenarioRunResponse> {
    /// The device's latest Scenario Run; no value until its first Run since the daemon started.
    pub fn scenario_run(device_id: &str) -> Self {
        device("scenarioRun", device_id)
    }
}

impl Topic<api::QuitSettingsResponse> {
    pub fn quit_settings() -> Self {
        global("quitSettings")
    }
}

impl Topic<api::CaptureSettings> {
    pub fn capture_settings() -> Self {
        global("captureSettings")
    }
}

impl Topic<api::PlatformSetupResponse> {
    pub fn platform_setup() -> Self {
        global("platformSetup")
    }
}

impl Topic<api::ToolsetsResponse> {
    pub fn toolsets() -> Self {
        global("toolsets")
    }
}

impl Topic<api::NetworkSharingStatus> {
    pub fn network_sharing() -> Self {
        global("networkSharing")
    }
}

impl Topic<api::WebMirrorStatus> {
    pub fn web_mirror() -> Self {
        global("webMirror")
    }
}

// Microphone.

impl Topic<api::MicrophoneState> {
    pub fn microphone(device_id: &str) -> Self {
        // `timestamp` is a number of seconds here, a date in other payloads.
        Self::undated("microphone", Some(device_id), none())
    }
}

impl Topic<api::MicrophonePresetCollection> {
    pub fn microphone_presets(application_id: &str) -> Self {
        Self::plain("microphonePresets", None, parameters([("applicationId", application_id)]))
    }
}

impl Topic<api::MicrophoneInputLevel> {
    /// `None` is the Mac's default input.
    pub fn microphone_input_level(input: Option<&str>) -> Self {
        let parameters = input.map_or_else(none, |input| parameters([("input", input)]));
        Self::plain("microphoneInputLevel", None, parameters)
    }
}

impl Topic<api::MicrophoneDriverState> {
    pub fn microphone_driver() -> Self {
        global("microphoneDriver")
    }
}

impl Topic<api::SoundOutputState> {
    /// The device's sound output now and each change of it, its level included.
    pub fn sound_output(device_id: &str) -> Self {
        device("soundOutput", device_id)
    }
}

// Camera and Location trip: pushed by their owner in the daemon at each change it makes.

impl Reading<api::CameraRuntimeHealthResponse> {
    /// The device's Camera state, each time a Camera lifecycle operation (from any client) leaves
    /// the device in a new state. Unavailable when the first read could not run (no Camera on the
    /// device, device off) until the next operation.
    pub fn camera(device_id: &str) -> Self {
        reading("camera", device_id)
    }
}

impl Topic<api::LocationTripStatusResponse> {
    /// The device's Location trip at every status the trip player takes. `idle` until the device's
    /// first trip since the daemon started; a finished trip stays in its terminal phase until the
    /// next one starts.
    pub fn location_trip(device_id: &str) -> Self {
        device("locationTrip", device_id)
    }
}

impl Topic<api::LocationTripPathResponse> {
    /// The road of the device's trip, pushed once per trip and when a teleport or a clear ends it;
    /// `pathRevision` matches the `locationTrip` status's.
    pub fn location_trip_path(device_id: &str) -> Self {
        device("locationTripPath", device_id)
    }
}

// Location, saved Deep Links, App Data and permissions.

impl Reading<api::LocationReadbackResponse> {
    /// The device's simulated location. On the iOS Simulator a location set outside Trail cannot be
    /// read back.
    pub fn location(device_id: &str) -> Self {
        reading("location", device_id)
    }
}

impl Topic<api::LocationPlacesResponse> {
    /// The saved places, after every change made through Trail by anyone.
    pub fn location_places() -> Self {
        global("locationPlaces")
    }
}

impl Topic<api::SavedDeepLinkCollectionResponse> {
    /// One application's saved Deep Links, after every link saved or deleted through Trail.
    pub fn deep_links(application_id: &str) -> Self {
        let expected = application_id.to_owned();
        Self::mapped(
            "deepLinks",
            None,
            parameters([("applicationId", application_id)]),
            move |collection: api::SavedDeepLinkCollectionResponse| saved_deep_links(collection, &expected),
        )
    }
}

/// A library of another application, or a link without a scheme, is not the answer to this topic.
fn saved_deep_links(
    collection: api::SavedDeepLinkCollectionResponse,
    expected_application_id: &str,
) -> TrailClientResult<api::SavedDeepLinkCollectionResponse> {
    if collection.application_id != expected_application_id {
        return Err(decoding_error("applicationId"));
    }
    let valid = |link: &api::SavedDeepLink| {
        link.application_id == expected_application_id
            && link.url.split_once(':').is_some_and(|(scheme, _)| {
                scheme.starts_with(|first: char| first.is_ascii_alphabetic())
                    && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
            })
    };
    if !collection.links.iter().all(valid) {
        return Err(decoding_error("deepLink"));
    }
    Ok(collection)
}

impl Reading<api::AppDataSourcesResponse> {
    pub fn app_data_sources(device_id: &str, application_id: &str) -> Self {
        application_reading("appDataSources", device_id, application_id)
    }
}

impl Reading<api::AppDataContentResponse> {
    pub fn app_data_content(device_id: &str, application_id: &str, source_id: &str) -> Self {
        let parameters = parameters([("applicationId", application_id), ("sourceId", source_id)]);
        Self::reading("appDataContent", device_id, parameters)
    }
}

impl Reading<api::AppDataTableResponse> {
    /// One page of one table.
    pub fn app_data_table(
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: u64,
        limit: Option<u64>,
        include_internal: bool,
    ) -> Self {
        let mut parameters = parameters([
            ("applicationId", application_id),
            ("sourceId", source_id),
            ("table", table),
            ("offset", &offset.to_string()),
            ("includeInternal", if include_internal { "true" } else { "false" }),
        ]);
        if let Some(limit) = limit {
            parameters.insert("limit".to_owned(), limit.to_string());
        }
        Self::reading("appDataTable", device_id, parameters)
    }
}

impl Reading<api::AppPermissionsResponse> {
    pub fn permissions(device_id: &str, application_id: &str) -> Self {
        application_reading("permissions", device_id, application_id)
    }
}

// The screen trees, read by the daemon while observed: one read per shared observation whatever the
// number of subscribers with the same parameters. Parameters are normalized here (defaults left out,
// layers in declaration order, the interval clamped) so callers that ask for the same tree share the
// daemon's read.

const DEFAULT_INTERVAL_MILLISECONDS: u64 = 250;
const INTERVAL_MILLISECONDS: std::ops::RangeInclusive<u64> = 250..=2_000;

/// Adds `intervalMs` unless it is the default once clamped, so equal reads share one key.
fn add_interval(requested: Option<u64>, parameters: &mut BTreeMap<String, String>) {
    let Some(requested) = requested else { return };
    let clamped = requested.clamp(*INTERVAL_MILLISECONDS.start(), *INTERVAL_MILLISECONDS.end());
    if clamped != DEFAULT_INTERVAL_MILLISECONDS {
        parameters.insert("intervalMs".to_owned(), clamped.to_string());
    }
}

impl Reading<api::PerceptionSnapshotResponse> {
    /// The canonical perception snapshot of `application_id`. `interval_milliseconds` is the
    /// daemon's pause after each read, clamped to 250...2000; `None` is the fastest, 250.
    pub fn perception(device_id: &str, application_id: &str, interval_milliseconds: Option<u64>) -> Self {
        let mut parameters = parameters([("applicationId", application_id)]);
        add_interval(interval_milliseconds, &mut parameters);
        Self::reading("perception", device_id, parameters)
    }
}

impl Reading<api::AccessibilityTreeResponse> {
    /// The canonical accessibility tree. `interval_milliseconds` as for `perception`.
    pub fn accessibility_tree(
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
        interval_milliseconds: Option<u64>,
    ) -> Self {
        use api::AccessibilityTreeLayer as Layer;
        let mut parameters = none();
        if detail != api::AccessibilityTreeDetail::Standard {
            parameters.insert("detail".to_owned(), detail.as_str().to_owned());
        }
        if let Some(application_id) = application_id {
            parameters.insert("applicationId".to_owned(), application_id.to_owned());
        }
        if !include.is_empty() {
            let layers: Vec<&str> = [Layer::Keyboard, Layer::Offscreen, Layer::System]
                .iter()
                .filter(|layer| include.contains(layer))
                .map(Layer::as_str)
                .collect();
            parameters.insert("include".to_owned(), layers.join(","));
        }
        add_interval(interval_milliseconds, &mut parameters);
        Self::reading("accessibilityTree", device_id, parameters)
    }
}

// Fold and rotation lock.

impl Reading<api::DeviceFoldResponse> {
    /// The fold of a foldable device (lit panel, hinge angle, pose). A device that is not foldable,
    /// or is off, is an unavailable reading.
    pub fn device_fold(device_id: &str) -> Self {
        reading("fold", device_id)
    }
}

impl Reading<api::DeviceRotationLockResponse> {
    /// The device's own "rotate automatically" setting. A device without a rotation lock
    /// (simulator, emulator, iPhone) is an unavailable reading.
    pub fn device_rotation_lock(device_id: &str) -> Self {
        reading("rotationLock", device_id)
    }
}

// The screen gate and its parts. The `screenGate` topic carries three readings in one object; each
// part observes the same topic and reads only its member, so every subscription of a part is the one
// shared observation in the daemon.

const SCREEN_GATE: &str = "screenGate";

/// What on screen stands between the user and the app: the three readings the daemon sends together
/// whenever any of them changes.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenGate {
    pub protected_screen: TrailObservedReading<api::ProtectedScreenResponse>,
    pub device_lock: TrailObservedReading<api::SessionProbeResponse>,
    pub biometric_prompt: TrailObservedReading<api::BiometricPromptResponse>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ScreenGateWire {
    protected_screen: ReadingWire<api::ProtectedScreenResponse>,
    device_lock: ReadingWire<api::SessionProbeResponse>,
    biometric_prompt: ReadingWire<api::BiometricPromptResponse>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ProtectedScreenPart {
    protected_screen: ReadingWire<api::ProtectedScreenResponse>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceLockPart {
    device_lock: ReadingWire<api::SessionProbeResponse>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct BiometricPromptPart {
    biometric_prompt: ReadingWire<api::BiometricPromptResponse>,
}

impl Topic<ScreenGate> {
    /// The device's `screenGate` topic whole.
    pub fn screen_gate(device_id: &str) -> Self {
        Self::mapped(SCREEN_GATE, Some(device_id), none(), |gate: ScreenGateWire| {
            Ok(ScreenGate {
                protected_screen: gate.protected_screen.read(SCREEN_GATE)?,
                device_lock: gate.device_lock.read(SCREEN_GATE)?,
                biometric_prompt: gate.biometric_prompt.read(SCREEN_GATE)?,
            })
        })
    }
}

impl Reading<api::ProtectedScreenResponse> {
    pub fn protected_screen(device_id: &str) -> Self {
        Self::mapped(SCREEN_GATE, Some(device_id), none(), |gate: ProtectedScreenPart| {
            gate.protected_screen.read(SCREEN_GATE)
        })
    }
}

impl Reading<api::SessionProbeResponse> {
    /// The device's lock through the Session probe; the probe never drives the Runner.
    pub fn device_lock(device_id: &str) -> Self {
        Self::mapped(SCREEN_GATE, Some(device_id), none(), |gate: DeviceLockPart| gate.device_lock.read(SCREEN_GATE))
    }
}

impl Reading<api::BiometricPromptResponse> {
    pub fn biometric_prompt(device_id: &str) -> Self {
        Self::mapped(SCREEN_GATE, Some(device_id), none(), |gate: BiometricPromptPart| {
            gate.biometric_prompt.read(SCREEN_GATE)
        })
    }
}

// Screen reader. Commands and the switch stay on their REST calls with the receipt.

impl Reading<api::ScreenReaderStateResponse> {
    /// On or off and which reader.
    pub fn screen_reader(device_id: &str) -> Self {
        reading("screenReader", device_id)
    }
}

impl Reading<api::ScreenReaderReadResponse> {
    /// The element under the reader's cursor; unavailable while the reader is off.
    pub fn screen_reader_cursor(device_id: &str) -> Self {
        reading("screenReaderCursor", device_id)
    }
}

impl Topic<api::ScreenReaderUtterance> {
    /// Every phrase the reader says from the subscription on, one event each, in mark order. A
    /// command's receipt carries its phrases too and they also come here: keep the highest mark
    /// seen and skip what is at or below it.
    pub fn screen_reader_speech(device_id: &str) -> Self {
        device("screenReaderSpeech", device_id)
    }
}

// Slow tool states: the daemon's one read per observation, delivered as a reading.

impl Reading<api::PerformanceSampleResponse> {
    /// The latest performance sample of the device, of an application or process when named.
    pub fn performance(device_id: &str, application_id: Option<&str>, process_id: Option<u32>) -> Self {
        let mut parameters = none();
        if let Some(application_id) = application_id {
            parameters.insert("applicationId".to_owned(), application_id.to_owned());
        }
        if let Some(process_id) = process_id {
            parameters.insert("processId".to_owned(), process_id.to_string());
        }
        Self::reading("performance", device_id, parameters)
    }
}

impl Reading<api::SimulatorProfileResponse> {
    /// The Simulator's system services; with `bundle_id`, also what that installed app declares.
    pub fn simulator_services(device_id: &str, bundle_id: Option<&str>) -> Self {
        let parameters = bundle_id.map_or_else(none, |bundle_id| parameters([("bundleId", bundle_id)]));
        Self::reading("simulatorServices", device_id, parameters)
    }
}

impl Reading<api::AccessibilitySettingsResponse> {
    pub fn accessibility_settings(device_id: &str, mode: api::AccessibilitySettingsReadMode) -> Self {
        Self::reading("accessibilitySettings", device_id, parameters([("mode", mode.as_str())]))
    }
}

impl Reading<api::ReactNativeStatusResponse> {
    /// The app's React Native inspection status. Never opens a debugger session.
    pub fn react_native(device_id: &str, application_id: &str) -> Self {
        application_reading("reactNative", device_id, application_id)
    }
}

impl Reading<api::NetworkTrafficStateResponse> {
    pub fn network_traffic(device_id: &str) -> Self {
        reading("networkTraffic", device_id)
    }
}

impl Reading<api::BiometricEnrollmentResponse> {
    pub fn biometric_enrollment(device_id: &str) -> Self {
        reading("biometricEnrollment", device_id)
    }
}

impl Reading<api::ApplicationListResponse> {
    pub fn applications(device_id: &str) -> Self {
        reading("applications", device_id)
    }
}

impl Reading<api::RegionalSettingsResponse> {
    /// The device's language, region, time zone and time.
    pub fn regional(device_id: &str) -> Self {
        reading("regional", device_id)
    }
}

impl Reading<api::NetworkConditionStateResponse> {
    /// Unavailable without a traffic that can be shaped.
    pub fn network_condition(device_id: &str) -> Self {
        reading("networkCondition", device_id)
    }
}

impl Reading<api::HostCameraCatalogResponse> {
    /// The Mac cameras the device's Camera can use as a webcam source. Trail's camera grant has no
    /// notification, so subscribe again after asking macOS for it.
    pub fn host_cameras(device_id: &str) -> Self {
        reading("hostCameras", device_id)
    }
}

impl Reading<api::ScreenInfoResponse> {
    /// The device's screen geometry; an unchanged geometry is not sent.
    pub fn screen_geometry(device_id: &str) -> Self {
        reading("screenGeometry", device_id)
    }
}
