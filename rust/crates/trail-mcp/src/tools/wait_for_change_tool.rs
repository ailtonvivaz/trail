//! `wait_for_state_change`: waits on the daemon's observation channel for a change the agent did not
//! cause (the device catalog, the Sessions, one device's application context, one app's permissions
//! and so on). Waits that follow an action are the screen waits; crashes have their own tools.

use std::time::Duration;

use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use trail_api as api;
use trail_client::{
    Refusal, ScreenGate, TrailClientError, TrailClientErrorCode, TrailObserved, TrailObservedReading, mapped,
};
use trail_client_models::*;

use crate::arguments::{TrailMcpArgumentError, decode};
use crate::client::Observations;
use crate::result::{self, ToolFailure, TrailMcpErrorPayload};
use crate::schema;
use crate::tool::Annotations;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse, structured};
use crate::values::values;
use serde_json::json;

pub(crate) fn wait_for_state_change() -> Tool {
    Tool {
        name: "wait_for_state_change".into(),
        title: "Wait for a state change".into(),
        description: "Waits for a change the agent did not cause in one state topic. Topics: devices (the device catalog), sessions (the Runtime Sessions), applicationContext (one device's focused application; deviceId) or permissions (one app's permissions; deviceId and applicationId, value {state: available, data} or {state: unavailable, error}), camera (one device's Camera replacement state as get_camera health reports it; deviceId, value {state: available, data} or {state: unavailable, error}), microphone (source and activity from get_microphone, deviceId), soundOutput (where the device plays on the Mac, deviceId), locationTrip (one device's Location trip, as get_location trip reports it; deviceId), locationTripPath (the road of that trip, once per trip: its pathRevision, point count, first and last point and destination, not every point; deviceId), deviceDrivers (who uses one device: every CLI, MCP server or Trail Desktop holding it, each until 15 s after it lets go, this server included; deviceId), screenReader (one device's screen reader on/off and which reader, as get_screen_reader status reports it; deviceId, value {state: available, data} or {state: unavailable, error}) or screenReaderCursor (the element under the screen reader's cursor, as get_screen_reader read cursor reports it; deviceId, unavailable while the reader is off; it changes when the reader speaks, so a touch on the device shows here) or networkCondition (the network condition of one device's current traffic, as get_network_condition reports it; deviceId, unavailable without a traffic that can be shaped) or hostCameras (the Mac cameras one device's Camera can use, as get_camera host_cameras reports them; deviceId) or screenGeometry (one device's screen geometry as get_screen reports it, on every turn or fold; deviceId), location (one device's simulated location, as get_location reports it; deviceId; on the iOS Simulator a location set outside Trail cannot be read back), locationPlaces (the saved places; no deviceId), microphonePresets (saved inputs for an applicationId, no deviceId), deepLinks (one app's saved Deep Links; applicationId, no deviceId) or appDataSources / appDataContent / appDataTable (one app's App Data as get_app_data reads it, read again when the app's data changes; deviceId and applicationId, plus sourceId for content and table and table for table, first page). Also, as the matching tool reports them (deviceId; value is a reading): perception (applicationId, intervalMs), accessibilityTree (detail, include, optional applicationId, intervalMs), screenGate (protected screen, device lock and biometric prompt, three readings), fold, performance (optional applicationId or processId), simulatorServices (optional applicationId), accessibilitySettings (mode), reactNative (applicationId), networkTraffic, biometricEnrollment, applications, regional, rotationLock (the auto-rotate setting of a physical Android device, as get_rotation_lock reports it); captures (the Capture gallery, no deviceId); commandLink (where the terminal `trail` command link points, as trail cli status reports it without the PATH fields: state absent, points_here, points_to_another_trail or not_trails, target, targetExists, targetVersion, channel; no deviceId; installing or removing the link stays a user action: trail cli install or Trail Desktop Settings). Without sinceRevision it returns the current value and its revision at once. With sinceRevision (from a previous call) it waits until a different revision arrives and returns {changed: true, revision, value}, or {changed: false, revision} on timeout. Revisions are only comparable within one daemon run: a revision lower than sinceRevision means the daemon restarted and the value was re-read. After an action use wait_for_screen_change, wait_for_settled or wait_for_element instead; crashes are not a state topic: use list_crashes.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("The app to watch: required by permissions, deepLinks, microphonePresets, App Data, perception and reactNative; optional for accessibilityTree, performance and simulatorServices.")),("detail", schema::described_enumeration("accessibilityTree only: standard (default) or full.", &values::<trail_client_models::AccessibilityTreeDetail>())),("deviceId", schema::described_string("Device selector for every topic but devices, sessions, locationPlaces, deepLinks, microphonePresets, captures and commandLink: canonical ID, short reference, exact name, or unique platform. Falls back to TRAIL_DEVICE, then automatic selection.")),("include", json!({"description": "accessibilityTree only: layers to keep beside the lean default.","items": schema::enumeration(&values::<trail_client_models::AccessibilityTreeLayer>()),"type": "array"})),("intervalMs", schema::integer_range(Some(250), Some(2000))),("mode", schema::described_enumeration("accessibilitySettings only: fast or full (default).", &values::<trail_client_models::AccessibilitySettingsReadMode>())),("processId", schema::integer_range(Some(1), None)),("sinceRevision", schema::integer_range(Some(0), None)),("sourceId", schema::described_string("App Data source id (from appDataSources); required by appDataContent and appDataTable.")),("table", schema::described_string("App Data table name; required by appDataTable.")),("timeoutMs", schema::integer_range(Some(1), Some(60000))),("topic", schema::described_enumeration("State topic to watch. crashes is refused: use list_crashes.", &["devices","sessions","applicationContext","permissions","camera","microphone","soundOutput","locationTrip","locationTripPath","deviceDrivers","screenReader","screenReaderCursor","networkCondition","hostCameras","screenGeometry","location","locationPlaces","deepLinks","microphonePresets","appDataSources","appDataContent","appDataTable","perception","accessibilityTree","screenGate","fold","performance","simulatorServices","accessibilitySettings","reactNative","networkTraffic","biometricEnrollment","captures","commandLink","applications","regional","rotationLock","crashes"]))], &["topic"]),
        annotations: Annotations { title: None, read_only_hint: true, destructive_hint: false, idempotent_hint: false, open_world_hint: false },
        output_schema: Some(schema::root_object(&[("changed", schema::described_boolean("True when a revision greater than sinceRevision arrived. False on timeout, and when no sinceRevision was given.")),("revision", schema::integer_range(Some(0), None)),("value", json!({"description": "The topic's value at `revision`. Absent on timeout."}))], &["changed","revision"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("wait_for_state_change", run);
}

const DEFAULT_TIMEOUT_MILLISECONDS: u64 = 10_000;
const APP_DATA_FALLBACK: &str = "Trail could not read the app's data right now; the next reading may recover.";

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: Arguments = decode(
        arguments,
        &[
            "topic",
            "deviceId",
            "applicationId",
            "sourceId",
            "table",
            "sinceRevision",
            "timeoutMs",
            "intervalMs",
            "detail",
            "include",
            "processId",
            "mode",
        ],
    )?;
    if !matches!(arguments.topic, Topic::AppDataContent | Topic::AppDataTable) {
        arguments.no_source()?;
    }
    if arguments.topic != Topic::AppDataTable {
        arguments.no_table()?;
    }
    arguments.read_options_fit()?;
    let wait = Wait { since: arguments.since_revision, timeout: arguments.timeout()? };
    let outcome = observed(&context, &arguments, &wait).await?;
    let verdict = if outcome.changed { "changed" } else { "unchanged" };
    let topic = structured(&arguments.topic)?;
    let topic = topic.as_str().unwrap_or_default();
    answer(&format!("{topic} {verdict} at revision {}.", outcome.revision), &outcome)
}

async fn observed(context: &ToolContext, arguments: &Arguments, wait: &Wait) -> Result<Outcome, ToolFailure> {
    let client = &context.client;
    let device = || context.device(arguments.device_id.as_deref());
    let outcome = match arguments.topic {
        Topic::Devices => {
            arguments.global()?;
            wait.value::<_, DeviceList>(client.observe_devices()).await?
        }
        Topic::Sessions => {
            arguments.global()?;
            wait.encoded(client.observe_sessions(), |value| {
                let sessions: Result<Vec<SessionSnapshot>, _> = value.snapshots.into_iter().map(mapped).collect();
                Ok(json!({ "sessions": structured(&sessions?)? }))
            })
            .await?
        }
        Topic::ApplicationContext => {
            arguments.no_application()?;
            let device = device()?;
            wait.value::<_, ApplicationContextSnapshot>(client.observe_application_context(&device)).await?
        }
        Topic::Microphone => {
            arguments.no_application()?;
            let device = device()?;
            wait.value::<_, MicrophoneState>(client.observe_microphone(&device)).await?
        }
        Topic::SoundOutput => {
            arguments.no_application()?;
            let device = device()?;
            wait.value::<_, SoundOutputState>(client.observe_sound_output(&device)).await?
        }
        Topic::LocationTrip => {
            arguments.no_application()?;
            let device = device()?;
            wait.value::<_, LocationTripStatus>(client.observe_location_trip(&device)).await?
        }
        Topic::LocationTripPath => {
            arguments.no_application()?;
            let device = device()?;
            wait.encoded(client.observe_location_trip_path(&device), |path| {
                let path: LocationTripPath = mapped(path)?;
                structured(&LocationTripPathSummary::from(&path))
            })
            .await?
        }
        Topic::ScreenReaderCursor => {
            arguments.no_application()?;
            let device = device()?;
            wait.encoded(client.observe_screen_reader_cursor(&device), |cursor| {
                reading(cursor, "Trail could not read the screen reader's cursor; is the reader on?", |cursor| {
                    ScreenReaderReadResult::from_wire(cursor, ScreenReaderReadKind::Cursor)
                        .map_err(Refusal::into_client)
                })
            })
            .await?
        }
        Topic::LocationPlaces => {
            arguments.global()?;
            wait.value::<_, LocationPlacesSnapshot>(client.observe_location_places()).await?
        }
        Topic::MicrophonePresets => {
            arguments.no_device()?;
            let application = arguments.application()?;
            wait.encoded(client.observe_microphone_presets(&application), |presets| {
                let presets = MicrophonePresetCollection::from_wire(presets, &application);
                structured(&presets.map_err(Refusal::into_client)?)
            })
            .await?
        }
        Topic::DeepLinks => {
            arguments.no_device()?;
            let application = arguments.application()?;
            wait.encoded(client.observe_deep_links(&application), |links| {
                let links = saved_deep_links(links, &application);
                structured(&links.map_err(Refusal::into_client)?)
            })
            .await?
        }
        Topic::DeviceDrivers => {
            arguments.no_application()?;
            let device = device()?;
            wait.encoded(client.observe_device_drivers(&device), |drivers| structured(&drivers)).await?
        }
        Topic::ScreenGate => {
            arguments.no_application()?;
            let device = device()?;
            wait.encoded(client.observe_screen_gate(&device), screen_gate).await?
        }
        Topic::Captures => {
            arguments.global()?;
            wait.value::<_, CaptureListResult>(client.observe_captures()).await?
        }
        Topic::CommandLink => {
            arguments.global()?;
            wait.encoded(client.observe_command_link(), |link| structured(&link)).await?
        }
        Topic::Crashes => {
            return refuse(
                "crashes is an event topic, not a state topic. Use list_crashes to read the crashes Trail saw.",
            );
        }
        Topic::Permissions => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_app_permissions(&device, &arguments.application()?);
            wait.reading::<_, AppPermissionsResult>(
                readings,
                "Trail could not read the app's permissions right now; the next reading may recover.",
            )
            .await?
        }
        Topic::Camera => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_camera(&device);
            wait.reading::<_, CameraRuntimeHealthResult>(
                readings,
                "Trail could not read the device's Camera state; the next Camera change publishes it.",
            )
            .await?
        }
        Topic::ScreenReader => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_screen_reader(&device);
            wait.reading::<_, ScreenReaderStateResult>(
                readings,
                "Trail could not read the device's screen reader; the next reading may recover.",
            )
            .await?
        }
        Topic::NetworkCondition => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_network_condition(&device);
            wait.reading::<_, NetworkConditionState>(
                readings,
                "The device has no network traffic that can be shaped right now.",
            )
            .await?
        }
        Topic::HostCameras => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_host_cameras(&device);
            wait.reading::<_, HostCameraCatalogResult>(
                readings,
                "Trail could not list the Mac cameras for this device right now.",
            )
            .await?
        }
        Topic::ScreenGeometry => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_screen_geometry(&device);
            wait.reading::<_, ScreenInfo>(readings, "Trail could not read this device's screen geometry right now.")
                .await?
        }
        Topic::Location => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_location(&device);
            wait.reading::<_, LocationReadbackResult>(
                readings,
                "Trail could not read the device's location; set one first.",
            )
            .await?
        }
        Topic::AppDataSources => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_app_data_sources(&device, &arguments.application()?);
            wait.reading::<_, AppDataSourceList>(readings, APP_DATA_FALLBACK).await?
        }
        Topic::AppDataContent => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_app_data_content(&device, &arguments.application()?, arguments.source()?);
            wait.reading::<_, AppDataContentResult>(readings, APP_DATA_FALLBACK).await?
        }
        Topic::AppDataTable => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_app_data_table(
                &device,
                &arguments.application()?,
                arguments.source()?,
                arguments.table()?,
                0,
                None,
                false,
            );
            wait.reading::<_, AppDataTableResult>(readings, APP_DATA_FALLBACK).await?
        }
        Topic::Perception => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_perception(&device, &arguments.application()?, arguments.interval_ms);
            wait.reading::<_, PerceptionSnapshot>(
                readings,
                "Trail could not read the app's screen right now; is it in the foreground?",
            )
            .await?
        }
        Topic::AccessibilityTree => {
            let device = device()?;
            let readings = client.observe_accessibility_tree(
                &device,
                arguments.detail.unwrap_or(api::AccessibilityTreeDetail::Standard),
                arguments.application_id.as_deref(),
                arguments.include.as_deref().unwrap_or_default(),
                arguments.interval_ms,
            );
            wait.reading::<_, AccessibilityTreeResult>(
                readings,
                "Trail could not read the accessibility tree right now.",
            )
            .await?
        }
        Topic::Fold => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_fold(&device);
            wait.reading::<_, DeviceFoldResult>(readings, "Trail could not read the device's fold; is it a foldable?")
                .await?
        }
        Topic::Performance => {
            let device = device()?;
            let readings =
                client.observe_performance(&device, arguments.application_id.as_deref(), arguments.process()?);
            wait.reading::<_, PerformanceSample>(readings, "Trail could not sample the device's performance right now.")
                .await?
        }
        Topic::SimulatorServices => {
            let device = device()?;
            let readings = client.observe_simulator_services(&device, arguments.application_id.as_deref());
            wait.reading::<_, TrailSimulatorProfile>(
                readings,
                "Trail could not read the Simulator's services; is it an iOS Simulator?",
            )
            .await?
        }
        Topic::AccessibilitySettings => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_accessibility_settings(
                &device,
                arguments.mode.unwrap_or(api::AccessibilitySettingsReadMode::Full),
            );
            wait.reading::<_, AccessibilitySettingsResult>(
                readings,
                "Trail could not read the device's accessibility settings right now.",
            )
            .await?
        }
        Topic::ReactNative => {
            arguments.application()?;
            let device = device()?;
            let readings = client.observe_react_native(&device, &arguments.application()?);
            wait.reading::<_, ReactNativeStatus>(
                readings,
                "Trail could not read the app's React Native status right now.",
            )
            .await?
        }
        Topic::NetworkTraffic => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_network_traffic(&device);
            wait.reading::<_, NetworkTrafficState>(
                readings,
                "Trail could not read the device's Network capture state right now.",
            )
            .await?
        }
        Topic::BiometricEnrollment => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_biometric_enrollment(&device);
            wait.reading::<_, BiometricEnrollmentResult>(
                readings,
                "Trail could not read the device's biometric enrollment right now.",
            )
            .await?
        }
        Topic::Applications => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_applications(&device);
            wait.reading::<_, ApplicationList>(readings, "Trail could not list the device's applications right now.")
                .await?
        }
        Topic::Regional => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_regional(&device);
            wait.reading::<_, RegionalSettingsResult>(
                readings,
                "Trail could not read the device's regional settings right now.",
            )
            .await?
        }
        Topic::RotationLock => {
            arguments.no_application()?;
            let device = device()?;
            let readings = client.observe_rotation_lock(&device);
            wait.reading::<_, DeviceRotationLockResult>(
                readings,
                "Trail could not read the device's rotation lock; only a physical Android device has one.",
            )
            .await?
        }
    };
    Ok(outcome)
}

/// What an agent reads of a trip's road: its extent, not every point.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct LocationTripPathSummary {
    device_id: String,
    path_revision: u64,
    point_count: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    first: Option<LocationCoordinates>,
    #[serde(skip_serializing_if = "Option::is_none")]
    last: Option<LocationCoordinates>,
    #[serde(skip_serializing_if = "Option::is_none")]
    destination: Option<LocationPlace>,
}

impl From<&LocationTripPath> for LocationTripPathSummary {
    fn from(path: &LocationTripPath) -> Self {
        Self {
            device_id: path.device_id.clone(),
            path_revision: path.path_revision,
            point_count: path.points.len(),
            first: path.points.first().cloned(),
            last: path.points.last().cloned(),
            destination: path.destination.clone(),
        }
    }
}

/// The three readings of the `screenGate` topic, each in the reading shape.
fn screen_gate(gate: ScreenGate) -> Result<Value, ToolFailure> {
    Ok(json!({
        "protectedScreen": reading(
            gate.protected_screen,
            "Trail could not tell whether the screen is protected.",
            mapped::<ProtectedScreenResult, _>,
        )?,
        "deviceLock": reading(
            gate.device_lock,
            "Trail could not read the device's lock right now.",
            mapped::<SessionProbeResult, _>,
        )?,
        "biometricPrompt": reading(
            gate.biometric_prompt,
            "Trail could not tell whether a biometric prompt is up.",
            mapped::<BiometricPromptResult, _>,
        )?,
    }))
}

/// A reading in the daemon's own shape: `{state: "available", data}`, the same JSON as the matching
/// tool, or `{state: "unavailable", error}`, the error with Trail's guidance or `fallback`.
fn reading<W, M: Serialize>(
    observed: TrailObservedReading<W>,
    fallback: &str,
    model: impl FnOnce(W) -> Result<M, TrailClientError>,
) -> Result<Value, ToolFailure> {
    match observed {
        TrailObservedReading::Available(data) => {
            Ok(json!({ "state": "available", "data": structured(&model(data)?)? }))
        }
        TrailObservedReading::Unavailable(failure) => {
            let message = result::agent_guidance(&failure).unwrap_or_else(|| fallback.to_owned());
            let mut error = TrailMcpErrorPayload::new(failure.code.as_str(), message, failure.retryable);
            error.causes = failure.causes.iter().map(|cause| cause.as_str().to_owned()).collect();
            error.details = result::agent_details(&failure);
            Ok(json!({ "state": "unavailable", "error": structured(&error)? }))
        }
    }
}

struct Wait {
    since: Option<u64>,
    timeout: Duration,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
struct Outcome {
    changed: bool,
    revision: u64,
    /// The topic's value; absent when the wait timed out.
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<Value>,
}

impl Wait {
    /// A topic whose payload is the model `M`.
    async fn value<W, M>(&self, observations: Observations<W>) -> Result<Outcome, ToolFailure>
    where
        M: TryFrom<W> + Serialize,
        M::Error: Refusal,
    {
        self.encoded(observations, |value| structured(&mapped::<M, _>(value)?)).await
    }

    /// A topic whose payload is a reading of the model `M`.
    async fn reading<W, M>(
        &self,
        observations: Observations<TrailObservedReading<W>>,
        fallback: &str,
    ) -> Result<Outcome, ToolFailure>
    where
        M: TryFrom<W> + Serialize,
        M::Error: Refusal,
    {
        self.encoded(observations, |observed| reading(observed, fallback, mapped::<M, _>)).await
    }

    /// Reads until a revision different from `since` arrives (or, without `since`, until the first
    /// value), or the timeout ends the wait.
    async fn encoded<V>(
        &self,
        mut observations: Observations<V>,
        encode: impl Fn(V) -> Result<Value, ToolFailure>,
    ) -> Result<Outcome, ToolFailure> {
        // The highest revision the wait has seen, for the timeout answer.
        let mut current = self.since.unwrap_or(0);
        let deadline = tokio::time::sleep(self.timeout);
        tokio::pin!(deadline);
        loop {
            let observed = tokio::select! {
                biased;
                observed = observations.next() => observed,
                () = &mut deadline => return Ok(Outcome { changed: false, revision: current, value: None }),
            };
            let Some(observed) = observed else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::DaemonUnavailable,
                    "The observation ended before a value arrived.",
                )
                .retryable(true)
                .into());
            };
            // Every other element carries no new state: the client reconnects by itself and the next
            // value is the truth.
            let TrailObserved::Value { value, revision } = observed? else { continue };
            current = current.max(revision);
            // Different, not greater: revisions restart with the daemon, so a lower one is a re-read
            // after a restart and counts as a change too.
            match self.since {
                None => return Ok(Outcome { changed: false, revision, value: Some(encode(value)?) }),
                Some(since) if since != revision => {
                    return Ok(Outcome { changed: true, revision, value: Some(encode(value)?) });
                }
                Some(_) => {}
            }
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Topic {
    Devices,
    Sessions,
    ApplicationContext,
    Permissions,
    Camera,
    Microphone,
    SoundOutput,
    LocationTrip,
    LocationTripPath,
    DeviceDrivers,
    ScreenReader,
    ScreenReaderCursor,
    NetworkCondition,
    HostCameras,
    ScreenGeometry,
    Location,
    LocationPlaces,
    DeepLinks,
    MicrophonePresets,
    AppDataSources,
    AppDataContent,
    AppDataTable,
    Perception,
    AccessibilityTree,
    ScreenGate,
    Fold,
    Performance,
    SimulatorServices,
    AccessibilitySettings,
    ReactNative,
    NetworkTraffic,
    BiometricEnrollment,
    Captures,
    CommandLink,
    Applications,
    Regional,
    RotationLock,
    Crashes,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    topic: Topic,
    device_id: Option<String>,
    application_id: Option<String>,
    source_id: Option<String>,
    table: Option<String>,
    since_revision: Option<u64>,
    timeout_ms: Option<u64>,
    interval_ms: Option<u64>,
    detail: Option<api::AccessibilityTreeDetail>,
    include: Option<Vec<api::AccessibilityTreeLayer>>,
    process_id: Option<i64>,
    mode: Option<api::AccessibilitySettingsReadMode>,
}

impl Arguments {
    /// intervalMs, detail, include, processId and mode only on the topics that read with them.
    fn read_options_fit(&self) -> Result<(), ToolFailure> {
        if let Some(interval) = self.interval_ms {
            if !matches!(self.topic, Topic::Perception | Topic::AccessibilityTree) {
                return refuse("intervalMs only applies to the perception and accessibilityTree topics.");
            }
            if !(250..=2_000).contains(&interval) {
                return refuse("intervalMs must be within 250...2000.");
            }
        }
        if self.topic != Topic::AccessibilityTree && (self.detail.is_some() || self.include.is_some()) {
            return refuse("detail and include only apply to the accessibilityTree topic.");
        }
        if let Some(process) = self.process_id {
            if self.topic != Topic::Performance {
                return refuse("processId only applies to the performance topic.");
            }
            if process <= 0 {
                return refuse("processId must be positive.");
            }
        }
        if self.topic != Topic::AccessibilitySettings && self.mode.is_some() {
            return refuse("mode only applies to the accessibilitySettings topic.");
        }
        Ok(())
    }

    fn process(&self) -> Result<Option<u32>, ToolFailure> {
        self.process_id
            .map(|process| u32::try_from(process).map_err(|_| TrailMcpArgumentError::invalid().into()))
            .transpose()
    }

    fn source(&self) -> Result<&str, ToolFailure> {
        match self.source_id.as_deref() {
            Some(source) if !source.is_empty() => Ok(source),
            _ => refuse("The appDataContent and appDataTable topics require sourceId."),
        }
    }

    fn no_source(&self) -> Result<(), ToolFailure> {
        match self.source_id {
            None => Ok(()),
            Some(_) => refuse("sourceId only applies to the appDataContent and appDataTable topics."),
        }
    }

    fn table(&self) -> Result<&str, ToolFailure> {
        match self.table.as_deref() {
            Some(table) if !table.is_empty() => Ok(table),
            _ => refuse("The appDataTable topic requires table."),
        }
    }

    fn no_table(&self) -> Result<(), ToolFailure> {
        match self.table {
            None => Ok(()),
            Some(_) => refuse("table only applies to the appDataTable topic."),
        }
    }

    fn global(&self) -> Result<(), ToolFailure> {
        self.no_device()?;
        self.no_application()
    }

    fn no_device(&self) -> Result<(), ToolFailure> {
        match self.device_id {
            None => Ok(()),
            Some(_) => refuse(
                "deviceId does not apply to the devices, sessions, locationPlaces, deepLinks, microphonePresets, captures and commandLink topics.",
            ),
        }
    }

    fn no_application(&self) -> Result<(), ToolFailure> {
        match self.application_id {
            None => Ok(()),
            Some(_) => refuse(
                "applicationId only applies to the permissions, deepLinks, microphonePresets, App Data, perception, reactNative, accessibilityTree, performance and simulatorServices topics.",
            ),
        }
    }

    fn application(&self) -> Result<String, ToolFailure> {
        match &self.application_id {
            Some(application) if !application.is_empty() => Ok(application.clone()),
            _ => refuse(
                "The permissions, deepLinks, microphonePresets, App Data, perception and reactNative topics require applicationId.",
            ),
        }
    }

    /// Bounded like the timeout of the screen waits.
    fn timeout(&self) -> Result<Duration, ToolFailure> {
        const MAXIMUM: u64 = SynchronizationLimits::MAXIMUM_TIMEOUT_MILLISECONDS;
        let timeout = self.timeout_ms.unwrap_or(DEFAULT_TIMEOUT_MILLISECONDS);
        if !(1..=MAXIMUM).contains(&timeout) {
            return refuse(format!("timeoutMs must be within 1...{MAXIMUM}."));
        }
        Ok(Duration::from_millis(timeout))
    }
}
