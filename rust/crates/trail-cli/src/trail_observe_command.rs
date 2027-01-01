use async_trait::async_trait;
use futures_util::StreamExt;
use serde::Serialize;
use serde_json::{Value, json};
use trail_api as api;
use trail_args::{Arg, Parsing, arg_enum, arguments};
use trail_base::this_host;
use trail_client::{ScreenGate, TrailClientError, TrailClientErrorCode, TrailObserved, TrailObservedReading};
use trail_client_models as models;

use crate::environment::{CommandEnvironment, Events};
use crate::trail_command_output::{encoded, line};
use crate::*;

arg_enum! {
    pub enum ObserveTopicArgument {
        Devices = "devices",
        Instances = "instances",
        Sessions = "sessions",
        ApplicationContext = "applicationContext",
        Permissions = "permissions",
        Camera = "camera",
        Microphone = "microphone",
        SoundOutput = "soundOutput",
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
        WebMirror = "webMirror",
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
        topic: ObserveTopicArgument = Arg::argument().help("Topic: devices, sessions, applicationContext, permissions, camera, microphone, soundOutput, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes."),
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
            .about("Follow a daemon state or event topic: devices, sessions, applicationContext, permissions, camera, microphone, soundOutput, locationTrip, locationTripPath, deviceDrivers, screenReader, screenReaderCursor, screenReaderSpeech, networkCondition, hostCameras, screenGeometry, location, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, appDataSources, appDataContent, appDataTable, perception, accessibilityTree, screenGate, fold, performance, simulatorServices, accessibilitySettings, reactNative, networkTraffic, biometricEnrollment, captures, deviceArt, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing, commandLink, applications, regional, rotationLock, devicePairings or crashes.")
            .discussion(concat!("State topics (every topic but crashes and screenReaderSpeech) print the current value first and then one line per change; --once prints that first value and exits. crashes and screenReaderSpeech are event topics: one line per crash created or updated, or per phrase the screen reader says, from now on. Every topic but devices, instances, sessions, crashes, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, captures, deviceArt, devicePairings, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing and commandLink takes --device like the other device commands; permissions also needs --app (the application bundle identifier) and prints a reading: the permissions, or why there are none right now. camera prints a reading of the Camera replacement state (as trail camera health reports it) each time any client changes it; microphone prints the current input source and activity each time they change. soundOutput prints where the device plays on the Mac, why it is silent and its level (as trail sound reports it). locationTrip prints the Location trip at every step; locationTripPath prints the trip's road once per trip (its revision, point count and destination). deviceDrivers prints who uses the device (CLI, MCP, Desktop), each client present until 15 s after its last lease. screenReader prints a reading of the reader's state (as trail screen-reader status reports it) each time it is switched; screenReaderCursor prints a reading of the element under its cursor (unavailable while the reader is off). networkCondition prints a reading of the network condition of the device's current traffic (as trail network condition status reports it). hostCameras prints a reading of the Mac cameras the device's Camera can use (as trail camera host-cameras reports it). screenGeometry prints a reading of the device's screen geometry (as trail screen info reports it) on every turn or fold. location prints a reading of the device's simulated location (as trail location get reports it); locationPlaces prints the saved places. microphonePresets needs --app and prints the number of saved microphone presets for that app. microphoneInputLevel (no --device; optional --input from trail microphone get) prints the live level of one of the Mac's inputs, which stays open while it runs; it never asks for microphone access. microphoneDriver (no --device) prints Trail Microphone's status and the open simulators without sound, as trail microphone driver reports it. deepLinks needs --app and prints that application's saved Deep Links. appDataSources (--app), appDataContent (--app --source) and appDataTable (--app --source --table, first page) print readings of the application's App Data as trail app-data reports it, again whenever the app's data changes. The screen and tool topics print readings of what the matching command reports, again on every change: perception (--app, as trail snapshot) and accessibilityTree (--detail, --include, optional --app, as trail accessibility tree), both with --interval-ms (250 to 2000, the daemon's pause between reads); screenGate (the protected screen, the device lock and the biometric prompt, the three together); fold (as trail fold status); performance (optional --app or --pid, as trail performance sample, about every 1.5 s); simulatorServices (optional --app, as trail simulator services list); accessibilitySettings (--mode fast or full, as trail accessibility settings); reactNative (--app, as trail rn status); networkTraffic (as trail network traffic status); biometricEnrollment (as trail biometrics enrollment); applications (the installed applications), regional (language, region, time zone) and rotationLock (the physical Android auto-rotate setting, as trail rotation status). instances follows local app instances and their supported operations. captures follows the gallery and the latest export (no --device). Use --json for all recent exports. devicePairings prints the Wi-Fi pairing attempts of physical devices (no --device), never the QR code or the pairing code. deviceArt prints the hardware profiles whose shell art Trail downloaded (no --device; a frame shows once its art is there). platformSetup prints what each platform needs and every setup job (no --device; as trail setup) on every change from the Desktop, the CLI or the MCP. hostReadiness prints the Doctor's host readiness (no --device; as trail doctor) on every change of the device catalog, platform setup, the adb local-network evidence or a device frame repair. quitSettings prints what quitting does (no --device; as trail quit-settings) on every change from the Desktop, the CLI or the MCP. toolsets prints the enabled MCP toolsets (no --device; as trail toolsets) on every change from the Desktop, the CLI or the MCP. networkSharing prints ", this_host!(), "'s network for physical devices (no --device; as trail network-sharing) on every change. commandLink prints where the terminal command link points (as trail cli status reports it, without the PATH fields; no --device) on every change in its folder. With --json every message is one NDJSON object (type value, event, dropped, resynchronized, stale or current). A stale line means the connection dropped and is being re-established."))
            .parses::<Self>()
    }
}

/// Where a printed message sits in its topic.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ObserveMark {
    Revision(u64),
    Offset(u64),
}

pub(crate) fn observe_prefix(topic: &str, mark: ObserveMark) -> String {
    match mark {
        ObserveMark::Revision(revision) => format!("{topic} rev={revision}"),
        ObserveMark::Offset(offset) => format!("{topic} #{offset}"),
    }
}

/// One message of a topic, as the `value` of its NDJSON object and as its text line.
pub(crate) type Rendered = Operation<(Value, String)>;

fn invalid(field: &str, message: impl Into<String>) -> TrailClientError {
    field_error(TrailClientErrorCode::InvalidArgument, message, "field", field)
}

/// The error shape of the CLI's JSON envelopes.
fn error_json(error: &TrailClientError) -> Value {
    let details: Vec<Value> =
        error.details.iter().map(|detail| json!({"key": detail.key, "value": detail.value})).collect();
    let causes: Vec<&str> = error.causes.iter().map(|cause| cause.as_str()).collect();
    json!({
        "code": error.code.as_str(),
        "message": error.message,
        "retryable": error.retryable,
        "correlationId": error.correlation_id,
        "details": details,
        "causes": causes,
    })
}

/// A topic whose payload is one client model.
fn typed<W, M: Serialize>(
    topic: &'static str,
    convert: impl Fn(W) -> Result<M, models::TrailClientError> + Send,
    describe: impl Fn(&M) -> String + Send,
) -> impl Fn(W, ObserveMark) -> Rendered + Send {
    move |wire, mark| {
        let value = convert(wire)?;
        Ok((encoded(&value)?, format!("{} {}", observe_prefix(topic, mark), describe(&value))))
    }
}

/// A reading in the daemon's reading shape: `{"state":"available","data":...}` (the same object
/// as the matching command's `--json` carries) or `{"state":"unavailable","error":...}`.
fn reading_json<M: Serialize>(reading: &TrailObservedReading<M>) -> Result<Value, TrailClientError> {
    Ok(match reading {
        TrailObservedReading::Available(value) => json!({"state": "available", "data": encoded(value)?}),
        TrailObservedReading::Unavailable(error) => json!({"state": "unavailable", "error": error_json(error)}),
    })
}

fn converted<W, M>(
    reading: TrailObservedReading<W>,
    convert: impl Fn(W) -> Result<M, models::TrailClientError>,
) -> Operation<TrailObservedReading<M>> {
    Ok(match reading {
        TrailObservedReading::Available(wire) => TrailObservedReading::Available(convert(wire)?),
        TrailObservedReading::Unavailable(error) => TrailObservedReading::Unavailable(error),
    })
}

/// A reading topic: `describe` for an available value, the error for an unavailable one.
fn reading<W, M: Serialize>(
    topic: &'static str,
    convert: impl Fn(W) -> Result<M, models::TrailClientError> + Send,
    describe: impl Fn(&M) -> String + Send,
) -> impl Fn(TrailObservedReading<W>, ObserveMark) -> Rendered + Send {
    move |wire, mark| {
        let value = converted(wire, &convert)?;
        let prefix = observe_prefix(topic, mark);
        let text = match &value {
            TrailObservedReading::Available(value) => format!("{prefix} {}", describe(value)),
            TrailObservedReading::Unavailable(error) => format!(
                "{prefix} unavailable [{}]: {}",
                error.code.as_str(),
                terminal_safe_log_text(&error.message, false)
            ),
        };
        Ok((reading_json(&value)?, text))
    }
}

fn observed_json_line<W>(
    observed: TrailObserved<W>,
    render: &impl Fn(W, ObserveMark) -> Rendered,
) -> Operation<String> {
    let text = |value: &Value| line(value).trim_end_matches('\n').to_owned();
    Ok(match observed {
        TrailObserved::Value { value, revision } => {
            let (value, _) = render(value, ObserveMark::Revision(revision))?;
            format!("{{\"type\":\"value\",\"revision\":{revision},\"value\":{}}}", text(&value))
        }
        TrailObserved::Event { value, offset } => {
            let (value, _) = render(value, ObserveMark::Offset(offset))?;
            format!("{{\"type\":\"event\",\"offset\":{offset},\"event\":{}}}", text(&value))
        }
        TrailObserved::Dropped { count } => format!("{{\"type\":\"dropped\",\"count\":{count}}}"),
        TrailObserved::Resynchronized => "{\"type\":\"resynchronized\"}".to_owned(),
        TrailObserved::Stale(error) => {
            format!("{{\"type\":\"stale\",\"error\":{}}}", text(&error_json(&error)))
        }
        TrailObserved::Current => "{\"type\":\"current\"}".to_owned(),
    })
}

fn observed_text_line<W>(
    observed: TrailObserved<W>,
    render: &impl Fn(W, ObserveMark) -> Rendered,
) -> Operation<String> {
    Ok(match observed {
        TrailObserved::Value { value, revision } => render(value, ObserveMark::Revision(revision))?.1,
        TrailObserved::Event { value, offset } => render(value, ObserveMark::Offset(offset))?.1,
        TrailObserved::Dropped { count } => format!("dropped {count} event(s): the reader was too slow"),
        TrailObserved::Resynchronized => "resynchronized: history was lost, reload what you need".to_owned(),
        TrailObserved::Stale(error) => {
            format!("stale: {}; reconnecting", terminal_safe_log_text(&error.message, false))
        }
        TrailObserved::Current => "current: reconnected, nothing changed".to_owned(),
    })
}

/// Prints what the stream yields until it ends or the command is interrupted; with `once`, until
/// the first value.
pub(crate) async fn run_observe<W: Send + 'static>(
    mut stream: Events<TrailObserved<W>>,
    once: bool,
    json: bool,
    environment: &dyn CommandEnvironment,
    render: impl Fn(W, ObserveMark) -> Rendered + Send,
) -> Operation {
    let consume = async move {
        while let Some(observed) = stream.next().await {
            let observed = observed?;
            let is_value = matches!(observed, TrailObserved::Value { .. });
            let stale = match &observed {
                TrailObserved::Stale(error) => Some(error.clone()),
                _ => None,
            };
            let text =
                if json { observed_json_line(observed, &render)? } else { observed_text_line(observed, &render)? };
            environment.write_stream_output(&format!("{text}\n"))?;
            if once {
                if is_value {
                    break;
                }
                // A one-shot read has nothing to wait for through a reconnect.
                if let Some(error) = stale {
                    return Err(error.into());
                }
            }
        }
        Operation::Ok(())
    };
    tokio::select! {
        biased;
        finished = consume => finished,
        () = environment.wait_for_interrupt() => Ok(()),
    }
}

/// `trail devices --follow`: the device catalog through the same observation and rendering as
/// `trail observe devices`, until interrupted.
pub(crate) async fn follow_devices(json: bool, environment: &dyn CommandEnvironment) -> Operation {
    let stream = environment.observe().devices();
    run_observe(stream, false, json, environment, typed("devices", models::DeviceList::try_from, devices_text)).await
}

fn joined_entries(head: String, entries: &[String]) -> String {
    if entries.is_empty() { head } else { format!("{head}: {}", entries.join(", ")) }
}

fn devices_text(list: &models::DeviceList) -> String {
    let devices: Vec<String> = list
        .devices
        .iter()
        .map(|device| {
            let seen = device_last_seen_text(device).map(|seen| format!(" ({seen})")).unwrap_or_default();
            format!("{} {}{seen}", device.reference, device_state_text(device))
        })
        .collect();
    joined_entries(format!("count={}", devices.len()), &devices)
}

/// What a device list prints as its state: the daemon's `displayState`, or the observed state
/// from a daemon that does not send one.
fn device_state_text(device: &models::DeviceDescriptor) -> &'static str {
    device.display_state.map_or_else(|| device.observed_state.as_str(), |state| state.as_str())
}

/// `last seen <local ISO-8601 date>` for a disconnected device.
fn device_last_seen_text(device: &models::DeviceDescriptor) -> Option<String> {
    if device.presence != Some(models::DevicePresence::Disconnected) {
        return None;
    }
    let instant =
        chrono::DateTime::from_timestamp_millis(device.last_seen_milliseconds?)?.with_timezone(&chrono::Local);
    let offset = instant.format("%z").to_string();
    let zone = if offset == "+0000" { "Z".to_owned() } else { offset };
    Some(format!("last seen {}{zone}", instant.format("%Y-%m-%dT%H:%M:%S")))
}

/// Whole points print without a decimal part (402, not 402.0).
fn whole_number(value: f64) -> String {
    if value == value.round() { format!("{}", value as i64) } else { swift_double(value) }
}

fn accessibility_read_mode(mode: Option<AccessibilitySettingsReadMode>) -> api::AccessibilitySettingsReadMode {
    match mode {
        Some(AccessibilitySettingsReadMode::Fast) => api::AccessibilitySettingsReadMode::Fast,
        Some(AccessibilitySettingsReadMode::Full) | None => api::AccessibilitySettingsReadMode::Full,
    }
}

impl ObserveTopicArgument {
    /// Topics that belong to the Mac, not to a device.
    fn is_global(self) -> bool {
        use ObserveTopicArgument as Topic;
        matches!(
            self,
            Topic::Devices
                | Topic::Instances
                | Topic::Sessions
                | Topic::Crashes
                | Topic::LocationPlaces
                | Topic::DeepLinks
                | Topic::MicrophonePresets
                | Topic::MicrophoneInputLevel
                | Topic::MicrophoneDriver
                | Topic::Captures
                | Topic::DeviceArt
                | Topic::DevicePairings
                | Topic::QuitSettings
                | Topic::PlatformSetup
                | Topic::HostReadiness
                | Topic::Toolsets
                | Topic::NetworkSharing
                | Topic::WebMirror
                | Topic::CommandLink
        )
    }

    fn needs_app(self) -> bool {
        use ObserveTopicArgument as Topic;
        matches!(
            self,
            Topic::Permissions
                | Topic::DeepLinks
                | Topic::MicrophonePresets
                | Topic::AppDataSources
                | Topic::AppDataContent
                | Topic::AppDataTable
                | Topic::Perception
                | Topic::ReactNative
        )
    }

    fn takes_optional_app(self) -> bool {
        use ObserveTopicArgument as Topic;
        matches!(self, Topic::AccessibilityTree | Topic::Performance | Topic::SimulatorServices)
    }
}

fn needs_app_message(topic: ObserveTopicArgument) -> TrailClientError {
    invalid("app", format!("The {} topic needs --app <bundle identifier>.", topic.as_str()))
}

impl ObserveCommand {
    fn validate_input(&self) -> Result<(), TrailClientError> {
        let topic = self.topic;
        if topic.is_global() && self.device.is_some() {
            return Err(invalid(
                "device",
                "--device does not apply to the devices, sessions, crashes, locationPlaces, deepLinks, microphonePresets, microphoneInputLevel, microphoneDriver, captures, deviceArt, devicePairings, quitSettings, platformSetup, hostReadiness, toolsets, networkSharing and commandLink topics.",
            ));
        }
        let app = self.app.as_deref();
        if !topic.needs_app() && !topic.takes_optional_app() && app.is_some() {
            return Err(invalid(
                "app",
                "--app only applies to the permissions, deepLinks, microphonePresets, App Data, perception, reactNative, accessibilityTree, performance and simulatorServices topics.",
            ));
        }
        if topic.takes_optional_app() && app.is_some_and(str::is_empty) {
            return Err(invalid("app", "--app needs a bundle identifier."));
        }
        if topic.needs_app() && app.is_none_or(str::is_empty) {
            return Err(needs_app_message(topic));
        }
        if topic == ObserveTopicArgument::ScreenReaderSpeech && self.once {
            return Err(invalid(
                "once",
                "screenReaderSpeech is an event topic with no current value; --once needs a state topic. Use `trail screen-reader read speech` to read what the reader said.",
            ));
        }
        if topic == ObserveTopicArgument::Crashes && self.once {
            return Err(invalid(
                "once",
                "crashes is an event topic with no current value; --once needs a state topic. Use `trail crash list` to read the crashes already saved.",
            ));
        }
        Ok(())
    }

    fn validate_app_data_input(&self) -> Result<(), TrailClientError> {
        use ObserveTopicArgument as Topic;
        let needs_source = matches!(self.topic, Topic::AppDataContent | Topic::AppDataTable);
        if !needs_source && self.source.is_some() {
            return Err(invalid("source", "--source only applies to the appDataContent and appDataTable topics."));
        }
        if needs_source && self.source.as_deref().is_none_or(str::is_empty) {
            let message = format!("The {} topic needs --source <source id>.", self.topic.as_str());
            return Err(invalid("source", message));
        }
        if self.topic != Topic::AppDataTable && self.table.is_some() {
            return Err(invalid("table", "--table only applies to the appDataTable topic."));
        }
        if self.topic == Topic::AppDataTable && self.table.as_deref().is_none_or(str::is_empty) {
            return Err(invalid("table", "The appDataTable topic needs --table <name>."));
        }
        Ok(())
    }

    /// Checks the read parameters against the topic; the accessibilityTree layers.
    fn validate_read_options(&self) -> Result<Vec<api::AccessibilityTreeLayer>, TrailClientError> {
        use ObserveTopicArgument as Topic;
        if let Some(interval) = self.interval_ms {
            if !matches!(self.topic, Topic::Perception | Topic::AccessibilityTree) {
                return Err(invalid(
                    "intervalMs",
                    "--interval-ms only applies to the perception and accessibilityTree topics.",
                ));
            }
            if !(250..=2_000).contains(&interval) {
                return Err(invalid("intervalMs", "--interval-ms must be within 250...2000."));
            }
        }
        if self.topic != Topic::AccessibilityTree && self.detail.is_some() {
            return Err(invalid("detail", "--detail only applies to the accessibilityTree topic."));
        }
        if self.topic != Topic::AccessibilityTree && !self.include.is_empty() {
            return Err(invalid("include", "--include only applies to the accessibilityTree topic."));
        }
        if let Some(pid) = self.pid {
            if self.topic != Topic::Performance {
                return Err(invalid("pid", "--pid only applies to the performance topic."));
            }
            if pid <= 0 {
                return Err(invalid("pid", "A performance process ID must be positive."));
            }
        }
        if self.topic != Topic::AccessibilitySettings && self.mode.is_some() {
            return Err(invalid("mode", "--mode only applies to the accessibilitySettings topic."));
        }
        Ok(accessibility_tree_layers(&self.include)?.into_iter().map(Into::into).collect())
    }

    async fn follow(&self, environment: &dyn CommandEnvironment) -> Operation {
        use ObserveTopicArgument as Topic;
        self.validate_input()?;
        self.validate_app_data_input()?;
        let layers = self.validate_read_options()?;
        let (once, json) = (self.once, self.json);
        let observe = environment.observe();
        // Same selection as every device command: --device, TRAIL_DEVICE, else the device in use;
        // the daemon resolves the selector on the channel.
        let device =
            if self.topic.is_global() { String::new() } else { select_device(self.device.as_deref(), environment)? };
        let device = device.as_str();
        let app = self.app.as_deref().unwrap_or_default();
        let optional_app = self.app.as_deref();
        let source = self.source.as_deref().unwrap_or_default();
        let interval = self.interval_ms.and_then(|interval| u64::try_from(interval).ok());

        macro_rules! follow {
            ($stream:expr, $render:expr) => {
                run_observe($stream, once, json, environment, $render).await
            };
        }

        match self.topic {
            Topic::Devices => follow!(observe.devices(), typed("devices", models::DeviceList::try_from, devices_text)),
            Topic::Instances => follow!(
                observe.instances(),
                typed("instances", models::TrailInstanceList::try_from, models::TrailInstanceList::summary)
            ),
            Topic::Sessions => follow!(observe.sessions(), sessions_message),
            Topic::ApplicationContext => follow!(observe.application_context(device), application_context_message),
            Topic::Permissions => follow!(
                observe.permissions(device, app),
                reading("permissions", models::AppPermissionsResult::try_from, permissions_text)
            ),
            Topic::Camera => follow!(
                observe.camera(device),
                reading("camera", models::CameraRuntimeHealthResult::try_from, camera_text)
            ),
            Topic::Microphone => follow!(
                observe.microphone(device),
                typed("microphone", models::MicrophoneState::try_from, |state: &models::MicrophoneState| {
                    let level = state.level.map(|level| format!(" level={}", swift_double(level))).unwrap_or_default();
                    format!(
                        "device={} source={} injecting={} pending={} permission={}{level}",
                        state.device_id, state.source, state.injecting, state.pending, state.permission
                    )
                })
            ),
            Topic::SoundOutput => follow!(
                observe.sound_output(device),
                typed("soundOutput", models::SoundOutputState::try_from, |state: &models::SoundOutputState| {
                    let level = state.level.map(|level| format!(" level={}", swift_double(level))).unwrap_or_default();
                    format!(
                        "device={} output={} silence={} played={}{level}",
                        state.device_id,
                        state.output,
                        state.silence.as_deref().unwrap_or("none"),
                        state.played
                    )
                })
            ),
            Topic::LocationTrip => follow!(
                observe.location_trip(device),
                typed("locationTrip", models::LocationTripStatus::try_from, trip_text)
            ),
            Topic::LocationTripPath => follow!(
                observe.location_trip_path(device),
                typed("locationTripPath", models::LocationTripPath::try_from, |path: &models::LocationTripPath| {
                    let destination = destination_name(path.destination.as_ref());
                    format!(
                        "device={} revision={} points={}{destination}",
                        path.device_id,
                        path.path_revision,
                        path.points.len()
                    )
                })
            ),
            Topic::DeviceDrivers => follow!(observe.device_drivers(device), device_drivers_message),
            Topic::ScreenReader => follow!(
                observe.screen_reader(device),
                reading("screenReader", models::ScreenReaderStateResult::try_from, screen_reader_state_text)
            ),
            Topic::ScreenReaderCursor => follow!(
                observe.screen_reader_cursor(device),
                reading(
                    "screenReaderCursor",
                    |wire| models::ScreenReaderReadResult::from_wire(wire, models::ScreenReaderReadKind::Cursor),
                    screen_reader_cursor_text
                )
            ),
            Topic::ScreenReaderSpeech => {
                run_observe(
                    observe.screen_reader_speech(device),
                    false,
                    json,
                    environment,
                    typed(
                        "screenReaderSpeech",
                        models::ScreenReaderUtterance::try_from,
                        |utterance: &models::ScreenReaderUtterance| {
                            let interrupted = if utterance.interrupted == Some(true) { " (interrupted)" } else { "" };
                            let text = terminal_safe_log_text(&utterance.text, true);
                            format!("mark={} {text}{interrupted}", utterance.mark)
                        },
                    ),
                )
                .await
            }
            Topic::NetworkCondition => follow!(
                observe.network_condition(device),
                reading("networkCondition", models::NetworkConditionState::try_from, network_condition_text)
            ),
            Topic::HostCameras => follow!(
                observe.host_cameras(device),
                reading("hostCameras", models::HostCameraCatalogResult::try_from, host_cameras_text)
            ),
            Topic::ScreenGeometry => follow!(
                observe.screen_geometry(device),
                reading("screenGeometry", models::ScreenInfo::try_from, screen_geometry_text)
            ),
            Topic::Location => follow!(
                observe.location(device),
                reading("location", models::LocationReadbackResult::try_from, location_text)
            ),
            Topic::LocationPlaces => follow!(
                observe.location_places(),
                typed(
                    "locationPlaces",
                    models::LocationPlacesSnapshot::try_from,
                    |library: &models::LocationPlacesSnapshot| format!("places={}", library.places.len())
                )
            ),
            Topic::MicrophonePresets => follow!(
                observe.microphone_presets(app),
                typed(
                    "microphonePresets",
                    |wire| models::MicrophonePresetCollection::from_wire(wire, app),
                    |value: &models::MicrophonePresetCollection| {
                        format!("app={} count={}", value.application_id, value.presets.len())
                    }
                )
            ),
            Topic::MicrophoneInputLevel => {
                follow!(observe.microphone_input_level(self.input.as_deref()), input_level_message)
            }
            Topic::MicrophoneDriver => follow!(
                observe.microphone_driver(),
                typed(
                    "microphoneDriver",
                    |wire| Ok(models::MicrophoneDriverState::from(wire)),
                    |value: &models::MicrophoneDriverState| {
                        format!(
                            "status={} open={} withoutSound={}",
                            value.status.as_str(),
                            value.open_simulators.len(),
                            value.simulators_without_sound.len()
                        )
                    }
                )
            ),
            Topic::DeepLinks => follow!(
                observe.deep_links(app),
                typed("deepLinks", |wire| models::saved_deep_links(wire, app), deep_links_text)
            ),
            Topic::AppDataSources => follow!(
                observe.app_data_sources(device, app),
                reading("appDataSources", models::AppDataSourceList::try_from, app_data_sources_text)
            ),
            Topic::AppDataContent => follow!(
                observe.app_data_content(device, app, source),
                reading("appDataContent", models::AppDataContentResult::try_from, app_data_content_text)
            ),
            Topic::AppDataTable => follow!(
                observe.app_data_table(device, app, source, self.table.as_deref().unwrap_or_default(), 0, None, false),
                reading("appDataTable", models::AppDataTableResult::try_from, |page: &models::AppDataTableResult| {
                    format!(
                        "table={} rows={}/{} offset={}",
                        terminal_safe_log_text(&page.table, true),
                        page.rows.len(),
                        page.total_rows,
                        page.offset
                    )
                })
            ),
            Topic::Perception => follow!(
                observe.perception(device, app, interval),
                reading("perception", models::PerceptionSnapshot::try_from, perception_text)
            ),
            Topic::ReactNative => follow!(
                observe.react_native(device, app),
                reading("reactNative", models::ReactNativeStatus::try_from, react_native_text)
            ),
            Topic::PlatformSetup => follow!(observe.platform_setup(), platform_setup_message),
            Topic::HostReadiness => follow!(
                observe.host_readiness(),
                typed("hostReadiness", models::HostReadinessReport::try_from, host_readiness_text)
            ),
            Topic::QuitSettings => follow!(
                observe.quit_settings(),
                typed(
                    "quitSettings",
                    |wire| Ok(models::TrailQuitSettings::from(wire)),
                    |settings: &models::TrailQuitSettings| {
                        format!(
                            "keepInMenuBar={} devicesOnQuit={}",
                            settings.keep_in_menu_bar,
                            settings.devices_on_quit.as_str()
                        )
                    }
                )
            ),
            Topic::Toolsets => follow!(
                observe.toolsets(),
                typed("toolsets", |wire| Ok(models::TrailToolsetSettings::from(wire)), toolsets_text)
            ),
            Topic::NetworkSharing => follow!(
                observe.network_sharing(),
                typed("networkSharing", models::TrailNetworkSharingStatus::try_from, network_sharing_text)
            ),
            Topic::WebMirror => follow!(
                observe.web_mirror(),
                typed("webMirror", |wire| Ok(models::TrailWebMirrorStatus::from(wire)), web_mirror_text)
            ),
            Topic::DeviceArt => follow!(observe.device_art(), device_art_message),
            Topic::DevicePairings => follow!(
                observe.device_pairings(),
                typed("devicePairings", models::PhysicalDevicePairingList::try_from, pairings_text)
            ),
            Topic::CommandLink => follow!(observe.command_link(), command_link_message),
            Topic::Captures => {
                follow!(observe.captures(), typed("captures", models::CaptureListResult::try_from, captures_text))
            }
            Topic::AccessibilityTree => {
                let detail = match self.detail {
                    Some(AccessibilityTreeDetail::Full) => api::AccessibilityTreeDetail::Full,
                    Some(AccessibilityTreeDetail::Standard) | None => api::AccessibilityTreeDetail::Standard,
                };
                follow!(
                    observe.accessibility_tree(device, detail, optional_app, &layers, interval),
                    reading("accessibilityTree", models::AccessibilityTreeResult::try_from, tree_text)
                )
            }
            Topic::ScreenGate => follow!(observe.screen_gate(device), screen_gate_message),
            Topic::Fold => {
                follow!(observe.device_fold(device), reading("fold", models::DeviceFoldResult::try_from, fold_text))
            }
            Topic::Performance => follow!(
                observe.performance(device, optional_app, self.pid.and_then(|pid| u32::try_from(pid).ok())),
                reading("performance", models::PerformanceSample::try_from, performance_text)
            ),
            Topic::SimulatorServices => follow!(
                observe.simulator_services(device, optional_app),
                reading("simulatorServices", models::TrailSimulatorProfile::try_from, simulator_services_text)
            ),
            Topic::AccessibilitySettings => follow!(
                observe.accessibility_settings(device, accessibility_read_mode(self.mode)),
                reading(
                    "accessibilitySettings",
                    models::AccessibilitySettingsResult::try_from,
                    accessibility_settings_text
                )
            ),
            Topic::NetworkTraffic => follow!(
                observe.network_traffic(device),
                reading("networkTraffic", models::NetworkTrafficState::try_from, network_traffic_text)
            ),
            Topic::BiometricEnrollment => follow!(
                observe.biometric_enrollment(device),
                reading(
                    "biometricEnrollment",
                    models::BiometricEnrollmentResult::try_from,
                    |result: &models::BiometricEnrollmentResult| {
                        let sensor =
                            result.sensor.map(|sensor| format!(" sensor={}", sensor.as_str())).unwrap_or_default();
                        format!("device={} enrolled={}{sensor}", result.device_id, result.enrolled)
                    }
                )
            ),
            Topic::Applications => follow!(
                observe.applications(device),
                reading("applications", models::ApplicationList::try_from, applications_text)
            ),
            Topic::Regional => follow!(
                observe.regional(device),
                reading("regional", models::RegionalSettingsResult::try_from, regional_text)
            ),
            Topic::RotationLock => follow!(
                observe.device_rotation_lock(device),
                reading("rotationLock", models::DeviceRotationLockResult::try_from, rotation_lock_text)
            ),
            Topic::Crashes => run_observe(observe.crashes(), false, json, environment, crash_message).await,
        }
    }
}

#[async_trait]
impl TrailRun for ObserveCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome = self.follow(environment).await;
        output.finish("observe", self.json, outcome)
    }
}

fn sessions_message(wire: api::ObserveSessionsValue, mark: ObserveMark) -> Rendered {
    let sessions = wire.snapshots.into_iter().map(models::SessionSnapshot::try_from).collect::<Result<Vec<_>, _>>()?;
    let entries: Vec<String> =
        sessions.iter().map(|session| format!("{} {}", session.device_id, session.state.as_str())).collect();
    let text = joined_entries(format!("{} count={}", observe_prefix("sessions", mark), entries.len()), &entries);
    Ok((json!({"sessions": encoded(&sessions)?}), text))
}

fn application_context_message(wire: api::ApplicationContextResponse, mark: ObserveMark) -> Rendered {
    let context = models::ApplicationContextSnapshot::try_from(wire)?;
    let summary = application_context_text(&context)
        .split('\n')
        .filter(|line| !line.is_empty())
        .map(|line| line.replace('\t', " "))
        .collect::<Vec<_>>()
        .join("; ");
    let text = format!(
        "{} device={}: {}",
        observe_prefix("applicationContext", mark),
        context.device_id,
        terminal_safe_log_text(&summary, true)
    );
    Ok((encoded(&context)?, text))
}

fn device_drivers_message(wire: api::DeviceDriversResponse, mark: ObserveMark) -> Rendered {
    let controller = wire
        .controller
        .as_ref()
        .map(|driver| {
            let name = match &driver.client.name {
                Some(name) => format!("\"{}\"", terminal_safe_log_text(name, false)),
                None => driver.client.instance_id.clone(),
            };
            format!(" controller={name}({})", driver.client.kind.as_str())
        })
        .unwrap_or_default();
    let text = format!(
        "{} device={} {}{controller}",
        observe_prefix("deviceDrivers", mark),
        wire.device_id,
        device_drivers_text(&wire.drivers)
    );
    Ok((encoded(&wire)?, text))
}

fn input_level_message(wire: api::MicrophoneInputLevel, mark: ObserveMark) -> Rendered {
    let value = models::MicrophoneInputLevel::from(wire);
    let level = value.level.map(|level| format!(" level={}", swift_double(level))).unwrap_or_default();
    let reason = value.unavailable_reason.as_ref().map(|reason| format!(" unavailable={reason}")).unwrap_or_default();
    let text = format!("{}{level}{reason}", observe_prefix("microphoneInputLevel", mark));
    Ok((encoded(&value)?, text))
}

pub(crate) fn platform_setup_message(wire: api::PlatformSetupResponse, mark: ObserveMark) -> Rendered {
    let snapshot = models::TrailPlatformSetupSnapshot::try_from(wire)?;
    let text = crate::trail_setup_formatting::observe_line(&snapshot, &observe_prefix("platformSetup", mark));
    Ok((encoded(&snapshot)?, text))
}

fn device_art_message(wire: api::ObserveDeviceArtValue, mark: ObserveMark) -> Rendered {
    let profiles = if wire.profiles.is_empty() { "none".to_owned() } else { wire.profiles.join(",") };
    let text = format!("{} profiles={profiles}", observe_prefix("deviceArt", mark));
    Ok((encoded(&wire)?, text))
}

fn command_link_message(wire: api::ObserveCommandLinkValue, mark: ObserveMark) -> Rendered {
    let mut text = format!("{} state={}", observe_prefix("commandLink", mark), wire.state.as_str());
    if let Some(target) = &wire.target {
        let missing = if wire.target_exists == Some(false) { " (missing)" } else { "" };
        text += &format!(" target={target}{missing}");
    }
    if let Some(version) = &wire.target_version {
        text += &format!(" version={version}");
    }
    text += &format!(" channel={}", wire.channel.as_str());
    Ok((encoded(&wire)?, text))
}

fn screen_gate_message(gate: ScreenGate, mark: ObserveMark) -> Rendered {
    let protected = converted(gate.protected_screen, models::ProtectedScreenResult::try_from)?;
    let lock = converted(gate.device_lock, models::SessionProbeResult::try_from)?;
    let prompt = converted(gate.biometric_prompt, models::BiometricPromptResult::try_from)?;
    fn part<V>(name: &str, reading: &TrailObservedReading<V>, describe: impl Fn(&V) -> &'static str) -> String {
        match reading {
            TrailObservedReading::Available(value) => format!("{name}={}", describe(value)),
            TrailObservedReading::Unavailable(error) => {
                // The reason says which kind of unavailable (`device_locked`, `device_disconnected`).
                let code = error.code.as_str();
                match error.details.iter().find(|detail| detail.key == "reason") {
                    Some(reason) => format!("{name}=unavailable[{code}:{}]", reason.value),
                    None => format!("{name}=unavailable[{code}]"),
                }
            }
        }
    }
    let parts = [
        part("protectedScreen", &protected, |value| {
            value.protected_screen.as_ref().map_or("none", |screen| screen.kind.as_str())
        }),
        part("lock", &lock, |value| value.device_lock.map_or("none", |lock| lock.as_str())),
        part("biometricPrompt", &prompt, |value| if value.active { value.modality.as_str() } else { "none" }),
    ];
    let text = format!("{} {}", observe_prefix("screenGate", mark), parts.join(" "));
    let value = json!({
        "protectedScreen": reading_json(&protected)?,
        "deviceLock": reading_json(&lock)?,
        "biometricPrompt": reading_json(&prompt)?,
    });
    Ok((value, text))
}

fn crash_message(wire: api::ObserveCrashesEvent, mark: ObserveMark) -> Rendered {
    let change = wire.change.as_str();
    let crash = models::CrashSummary::try_from(wire.crash)?;
    let text = format!(
        "{} {change} {} {} {} {}",
        observe_prefix("crashes", mark),
        crash.id,
        crash.kind.as_str(),
        crash.application_id.as_deref().unwrap_or(&crash.process_name),
        terminal_safe_log_text(crash.headline().as_deref().unwrap_or("No message or exception was recorded."), false)
    );
    Ok((json!({"change": change, "crash": encoded(&crash)?}), text))
}

fn permissions_text(result: &models::AppPermissionsResult) -> String {
    let entries: Vec<String> = result
        .permissions
        .iter()
        .map(|permission| format!("{} {}", permission.kind.as_str(), permission.status.as_str()))
        .collect();
    let head = format!("device={} app={} count={}", result.device_id, result.bundle_id, entries.len());
    joined_entries(head, &entries)
}

fn camera_text(result: &models::CameraRuntimeHealthResult) -> String {
    let runtime = &result.runtime;
    let source = runtime
        .active_source
        .as_ref()
        .or(runtime.pending_source.as_ref())
        .map(|source| format!(" source={}", source.kind.as_str()))
        .unwrap_or_default();
    let application = runtime.application_id.as_ref().map(|app| format!(" app={app}")).unwrap_or_default();
    let diagnostic =
        runtime.diagnostic.as_ref().map(|diagnostic| format!(" [{}]", diagnostic.code)).unwrap_or_default();
    format!(
        "device={} state={} healthy={}{source}{application}{diagnostic}",
        result.device_id,
        runtime.state.as_str(),
        result.healthy
    )
}

fn destination_name(destination: Option<&models::LocationPlace>) -> String {
    destination.map(|place| format!(" to={}", terminal_safe_log_text(&place.name, false))).unwrap_or_default()
}

fn trip_text(status: &models::LocationTripStatus) -> String {
    let position = status
        .current_coordinates
        .map(|at| format!(" at={},{}", swift_double(at.latitude), swift_double(at.longitude)))
        .unwrap_or_default();
    let failure = status
        .failure_description
        .as_ref()
        .map(|failure| format!(" failure: {}", terminal_safe_log_text(failure, false)))
        .unwrap_or_default();
    format!(
        "device={} {}{} {:.0}%{position}{failure}",
        status.device_id,
        status.phase.as_str(),
        destination_name(status.destination.as_ref()),
        status.fraction_completed * 100.0
    )
}

fn screen_reader_state_text(result: &models::ScreenReaderStateResult) -> String {
    let variant = result.state.variant.map(|variant| format!("variant={} ", variant.as_str())).unwrap_or_default();
    let switch = if result.state.enabled { "on" } else { "off" };
    format!("device={} reader={} {variant}{switch}", result.device_id, result.state.reader.as_str())
}

fn screen_reader_cursor_text(result: &models::ScreenReaderReadResult) -> String {
    let Some(cursor) = &result.cursor else {
        return format!("device={} none", result.device_id);
    };
    let element = cursor.element_id.as_ref().map(|id| format!(" {id}")).unwrap_or_default();
    let label =
        cursor.label.as_ref().map(|label| format!(" {}", terminal_safe_log_text(label, true))).unwrap_or_default();
    let rotor = cursor
        .rotor
        .as_ref()
        .map(|rotor| format!(" rotor={}", terminal_safe_log_text(rotor, true)))
        .unwrap_or_default();
    format!("device={}{element}{label}{rotor}", result.device_id)
}

fn network_condition_text(state: &models::NetworkConditionState) -> String {
    let condition = &state.condition;
    let mut parts = vec![format!("traffic={}", state.traffic_id), format!("profile={}", condition.profile.as_str())];
    if condition.offline {
        parts.push("offline".to_owned());
    } else if condition.profile != models::NetworkConditionProfile::Unlimited {
        parts.extend([
            format!("down={}kbps", condition.down_kbps),
            format!("up={}kbps", condition.up_kbps),
            format!("latency={}ms", condition.latency_milliseconds),
            format!("loss={}", swift_double(condition.loss)),
        ]);
    }
    parts.join(" ")
}

fn host_cameras_text(result: &models::HostCameraCatalogResult) -> String {
    let catalog = &result.catalog;
    let preferred = catalog
        .devices
        .iter()
        .find(|camera| camera.is_default == Some(true))
        .map(|camera| format!(" default={}", camera.id))
        .unwrap_or_default();
    format!(
        "device={} authorization={} cameras={}{preferred}",
        result.device_id,
        catalog.authorization.as_str(),
        catalog.devices.len()
    )
}

fn screen_geometry_text(info: &models::ScreenInfo) -> String {
    let geometry = &info.geometry;
    let viewport = &geometry.viewport_in_screen_points;
    let mut parts = vec![
        format!("device={}", info.device_id),
        format!("orientation={}", geometry.orientation.as_str()),
        format!("viewport={}x{}", whole_number(viewport.width), whole_number(viewport.height)),
    ];
    if let Some(pixels) = &geometry.pixel_size {
        parts.push(format!("pixels={}x{}", pixels.width, pixels.height));
    }
    if let Some(physical) = geometry.device_physical_orientation {
        parts.push(format!("physical={}", physical.as_str()));
    }
    if let Some(display) = &geometry.display {
        parts.push(format!("display={}", display.identifier));
    }
    parts.join(" ")
}

fn location_text(result: &models::LocationReadbackResult) -> String {
    let state = match &result.state {
        models::LocationAppliedState::Set { coordinates, provenance, revision } => format!(
            "at={},{} via={} revision={revision}",
            swift_double(coordinates.latitude),
            swift_double(coordinates.longitude),
            provenance.as_str()
        ),
        models::LocationAppliedState::Cleared { provenance, revision } => {
            format!("cleared via={} revision={revision}", provenance.as_str())
        }
    };
    format!("device={} {state}", result.device_id)
}

fn deep_links_text(collection: &models::SavedDeepLinkCollection) -> String {
    let links: Vec<String> = collection.links.iter().map(|link| terminal_safe_log_text(&link.name, true)).collect();
    joined_entries(format!("app={} count={}", collection.application_id, links.len()), &links)
}

fn app_data_sources_text(list: &models::AppDataSourceList) -> String {
    let sources: Vec<String> = list
        .sources
        .iter()
        .map(|source| format!("{} {}", source.kind.as_str(), terminal_safe_log_text(&source.source_id, true)))
        .collect();
    joined_entries(format!("app={} count={}", list.application_id, sources.len()), &sources)
}

fn app_data_content_text(content: &models::AppDataContentResult) -> String {
    let entries: usize = content.groups.iter().map(|group| group.entries.len()).sum();
    format!(
        "app={} source={} kind={} entries={entries} tables={}",
        content.application_id,
        terminal_safe_log_text(&content.source_id, true),
        content.kind.as_str(),
        content.tables.len()
    )
}

fn perception_text(snapshot: &models::PerceptionSnapshot) -> String {
    let mut parts = vec![
        format!("device={}", snapshot.device_id),
        format!("app={}", snapshot.application_id),
        format!("elements={}", snapshot.elements.len()),
        format!("quality={}", snapshot.quality.as_str()),
    ];
    if let Some(readiness) = snapshot.readiness {
        parts.push(format!("readiness={}", readiness.as_str()));
    }
    if snapshot.keyboard_visible == Some(true) {
        parts.push("keyboard".to_owned());
    }
    parts.join(" ")
}

fn tree_text(tree: &models::AccessibilityTreeResult) -> String {
    let mut parts = vec![format!("device={}", tree.device_id)];
    if let Some(app) = &tree.application_id {
        parts.push(format!("app={app}"));
    }
    parts.push(format!("detail={}", tree.detail.as_str()));
    parts.push(format!("elements={}", tree.element_count));
    if let Some(truncation) = &tree.truncation {
        parts.push(format!("truncated={truncation}"));
    }
    parts.join(" ")
}

fn fold_text(result: &models::DeviceFoldResult) -> String {
    let state = &result.state;
    let mut parts = vec![format!("device={}", result.device_id), format!("posture={}", state.posture.as_str())];
    if let Some(hinge) = state.hinge_angle_degrees {
        parts.push(format!("hinge={}", whole_number(hinge)));
    }
    if let Some(pose) = state.pose {
        parts.push(format!("pose={}", pose.as_str()));
    }
    parts.push(format!("display={}", state.display_identifier));
    parts.join(" ")
}

fn performance_text(sample: &models::PerformanceSample) -> String {
    let mut parts = vec![format!("device={}", sample.device_id)];
    if let Some(app) = &sample.application_id {
        parts.push(format!("app={app}"));
    }
    if let Some(pid) = sample.selected_process_id {
        parts.push(format!("pid={pid}"));
    }
    if let Some(cpu) = sample.metrics.cpu_percent {
        parts.push(format!("cpu={cpu:.1}%"));
    }
    if let Some(memory) = sample.metrics.resident_memory_bytes {
        parts.push(format!("memory={}MB", memory / 1_048_576));
    }
    if let Some(hang) = &sample.metrics.hang {
        parts.push(format!("hang={}", hang.state.as_str()));
    }
    parts.join(" ")
}

fn simulator_services_text(profile: &models::TrailSimulatorProfile) -> String {
    let mut parts = Vec::new();
    if let Some(device) = &profile.device_id {
        parts.push(format!("device={device}"));
    }
    parts.push(format!("slim={}", if profile.slim_enabled { "on" } else { "off" }));
    if let Some(state) = &profile.state {
        parts.push(format!("condition={}", state.condition.as_str()));
        parts.push(format!("disabled={}", state.effective_disabled.len()));
        if !state.lost.is_empty() {
            parts.push(format!("lost={}", state.lost.len()));
        }
    }
    parts.join(" ")
}

fn accessibility_settings_text(result: &models::AccessibilitySettingsResult) -> String {
    let values: Vec<String> = result
        .settings
        .iter()
        .filter_map(|setting| {
            let value = setting.value.as_ref()?;
            Some(format!("{}={}", setting.key.as_str(), terminal_safe_log_text(value, true)))
        })
        .collect();
    joined_entries(format!("device={} mode={}", result.device_id, result.mode.as_str()), &values)
}

fn react_native_text(status: &models::ReactNativeStatus) -> String {
    let mut parts = vec![
        format!("device={}", status.device_id),
        format!("app={}", status.application_id),
        format!("state={}", status.state.as_str()),
    ];
    if let Some(metro) = &status.metro {
        parts.push(format!("metro={metro}"));
    }
    if let Some(version) = status.target.as_ref().and_then(|target| target.react_native_version.as_ref()) {
        parts.push(format!("reactNative={version}"));
    }
    parts.join(" ")
}

fn network_traffic_text(state: &models::NetworkTrafficState) -> String {
    let mut parts = vec![format!("device={}", state.device_id), format!("lifecycle={}", state.lifecycle.as_str())];
    if let Some(traffic) = &state.traffic_id {
        parts.push(format!("traffic={traffic}"));
    }
    if let Some(app) = &state.application_id {
        parts.push(format!("app={app}"));
    }
    if let Some(source) = state.source {
        parts.push(format!("source={}", source.as_str()));
    }
    parts.push(format!("connections={}", state.open_connection_count));
    parts.join(" ")
}

fn host_readiness_text(report: &models::HostReadinessReport) -> String {
    let probes: Vec<String> = report
        .probes
        .iter()
        .map(|probe| {
            let mut text = format!("{} {}", probe.adapter_id, probe.status.as_str());
            if let Some(toolchain) = &probe.toolchain {
                text += &format!(" xcode={}", toolchain.version);
                if let Some(selected) = &toolchain.selected_version {
                    text += &format!(" (selected {selected})");
                }
            }
            let attention = probe
                .physical_devices
                .iter()
                .filter(|device| device.checks.iter().any(|check| check.status != models::ReadinessCheckStatus::Passed))
                .count();
            if attention > 0 {
                text += &format!(" attention={attention}");
            }
            text
        })
        .collect();
    joined_entries(format!("canUseTrail={}", report.can_use_trail), &probes)
}

fn toolsets_text(settings: &models::TrailToolsetSettings) -> String {
    let enabled: Vec<&str> = models::TrailToolset::ALL
        .iter()
        .filter(|toolset| settings.enabled.contains(toolset))
        .map(|toolset| toolset.as_str())
        .collect();
    format!("enabled={}", enabled.join(","))
}

fn network_sharing_text(status: &models::TrailNetworkSharingStatus) -> String {
    format!(
        "enabled={} listening={} domains={} devices={} inUse={}",
        status.enabled,
        status.listening,
        status.domains.join(","),
        status.devices.len(),
        status.devices.iter().filter(|device| device.in_use).count()
    )
}

fn web_mirror_text(status: &models::TrailWebMirrorStatus) -> String {
    format!("enabled={} listening={} url={}", status.enabled, status.listening, status.url.as_deref().unwrap_or("none"))
}

fn pairings_text(list: &models::PhysicalDevicePairingList) -> String {
    let attempts: Vec<String> = list
        .pairings
        .iter()
        .map(|pairing| {
            let mut text = format!("{} {} {}", pairing.id, pairing.method.as_str(), pairing.state.as_str());
            if let Some(device) = &pairing.device_id {
                text += &format!(" {device}");
            }
            if let Some(diagnostic) = &pairing.diagnostic {
                text += &format!(" [{}]", diagnostic.code);
            }
            text
        })
        .collect();
    joined_entries(format!("count={}", attempts.len()), &attempts)
}

fn captures_text(list: &models::CaptureListResult) -> String {
    let recording = list.captures.iter().filter(|capture| capture.phase == models::CapturePhase::Recording).count();
    let mut text = format!("count={}", list.captures.len());
    if recording > 0 {
        text += &format!(" recording={recording}");
    }
    if let Some(newest) = list.captures.first() {
        text += &format!(" newest={} {} {}", newest.capture_id, newest.kind.as_str(), newest.phase.as_str());
    }
    let receipts = list.captures.iter().flat_map(|capture| capture.exports.iter().flatten());
    // The first of equally recent exports wins.
    let latest = receipts.reduce(|latest, next| if latest.started_at.0 < next.started_at.0 { next } else { latest });
    if let Some(latest) = latest {
        text += &format!(" latestExport={} {}", latest.export_id, latest.phase.as_str());
        if latest.phase == models::CaptureExportStatusPhase::Rendering
            && let Some(progress) = latest.progress
        {
            text += &format!(" {progress}%");
        }
    }
    text
}

fn applications_text(list: &models::ApplicationList) -> String {
    let user = list.applications.iter().filter(|application| !application.is_system).count();
    let selected = list.selected_application_id.as_ref().map(|id| format!(" selected={id}")).unwrap_or_default();
    format!("count={} user={user}{selected}", list.applications.len())
}

fn regional_text(result: &models::RegionalSettingsResult) -> String {
    let settings = &result.settings;
    let region = settings.region.as_ref().map(|region| format!(" region={region}")).unwrap_or_default();
    format!(
        "device={} languages={}{region} timeZone={}",
        result.device_id,
        settings.languages.join(","),
        settings.effective_time_zone
    )
}

fn rotation_lock_text(result: &models::DeviceRotationLockResult) -> String {
    let state = &result.state;
    let turns = state.locked_turns.map(|turns| format!(" lockedTurns={turns}")).unwrap_or_default();
    format!(
        "device={} automatic={} changedByTrail={}{turns}",
        result.device_id, state.automatic, state.changed_by_trail
    )
}
