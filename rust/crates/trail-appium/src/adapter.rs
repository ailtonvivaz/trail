//! Saved devices as devices Trail runs: starting one opens a session on its server and stopping it
//! ends that session. Nothing else opens one.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use reqwest::{Method, Url};
use serde_json::{Map, Value, json};
use tokio::sync::oneshot;
use trail_base::{
    Capabilities, ChangeSignal, DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform, EventStream, SharedClock,
    TrailError, TrailErrorCode, TrailResult, monotonic_deadline,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceDiscoveryProvider, DeviceObservedState, DeviceStartResult,
    DeviceStopResult, DiagnosticField, SafeDiagnostic,
};
use trail_logging::LogValue;
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, GenerationToken, SessionSetupFailure, SessionTeardownReport,
};
use trail_session::{RuntimePolicy, SessionAdapter};

use crate::client::WebDriverClient;
use crate::connection::AppiumConnection;
use crate::failure::{Effect, WebDriverFailure, trail_error};
use crate::farm_session::{FarmSession, SessionEnd};
use crate::ledger::{LedgerRecord, SessionLedger};
use crate::registry::{AppiumDevice, AppiumRegistry, StoredServer};
use crate::{LOG, locked};

/// How long a start waits for the server to give the session.
const OPENING_LIMIT: Duration = Duration::from_secs(240);
/// The request to open outlives the start, so a session born late can still be ended.
const OPENING_REQUEST_LIMIT: Duration = Duration::from_secs(600);
const ENDING_REQUEST_LIMIT: Duration = Duration::from_secs(30);
const ENDING_RETRY: Duration = Duration::from_secs(15);
/// What the server waits beyond Trail's own limit, so that Trail is the one that ends.
const SERVER_IDLE_MARGIN_SECONDS: u64 = 60;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AppiumSessionStatus {
    pub open_for: Duration,
    /// `None` while a command runs.
    pub closes_in: Option<Duration>,
    pub idle_limit: Duration,
}

enum DeviceState {
    Stopped(SessionEnd),
    Opening(String),
    Open(Arc<FarmSession>),
}

#[derive(Default)]
struct States {
    devices: HashMap<DeviceId, DeviceState>,
    /// Devices whose last request to open got no answer: a session may exist that Trail cannot
    /// name, until the server's own idle limit passed.
    blocked: HashMap<DeviceId, u64>,
}

/// What the four Appium adapters share.
pub struct AppiumHost {
    pub(crate) clock: SharedClock,
    registry: Arc<AppiumRegistry>,
    ledger: SessionLedger,
    states: Mutex<States>,
    changes: ChangeSignal<()>,
}

/// What it takes to reach a server again, for ending a session.
struct Ending {
    client: Arc<WebDriverClient>,
    session_id: String,
    attempt: String,
    idle_limit: Duration,
}

impl AppiumHost {
    pub fn new(registry: Arc<AppiumRegistry>, clock: SharedClock) -> Arc<Self> {
        let ledger = SessionLedger::new(registry.directory().to_path_buf());
        Arc::new(Self { clock, registry, ledger, states: Mutex::default(), changes: ChangeSignal::new() })
    }

    pub fn registry(&self) -> &Arc<AppiumRegistry> {
        &self.registry
    }

    /// One adapter per namespace.
    pub fn adapters(self: &Arc<Self>) -> Vec<Arc<dyn SessionAdapter>> {
        DeviceNamespace::APPIUM
            .into_iter()
            .map(|namespace| Arc::new(AppiumSessionAdapter { namespace, host: self.clone() }) as _)
            .collect()
    }

    /// Fires when a device turned on or off, including a session the server or the idle limit ended.
    pub fn changes(&self) -> EventStream<()> {
        self.changes.changes(None)
    }

    pub fn status(&self, device_id: &DeviceId) -> Option<AppiumSessionStatus> {
        let session = self.session(device_id)?;
        Some(AppiumSessionStatus {
            open_for: session.open_for(),
            closes_in: session.closes_in(),
            idle_limit: session.idle_limit,
        })
    }

    /// Why the device's last session ended, when a stop did not end it.
    pub fn end_reason(&self, device_id: &DeviceId) -> Option<&'static str> {
        match locked(&self.states).devices.get(device_id) {
            Some(DeviceState::Stopped(end)) if *end != SessionEnd::Stopped => Some(end.message()),
            _ => None,
        }
    }

    /// Ends every open session, when the daemon stops.
    pub async fn end_all_sessions(self: &Arc<Self>) -> Vec<CleanupFailure> {
        let on: Vec<DeviceId> = locked(&self.states)
            .devices
            .iter()
            .filter(|(_, state)| matches!(state, DeviceState::Opening(_) | DeviceState::Open(_)))
            .map(|(device_id, _)| device_id.clone())
            .collect();
        let stopped = futures_util::future::join_all(on.iter().map(|device_id| self.stop(device_id))).await;
        stopped.into_iter().filter_map(|stopped| stopped?.1).collect()
    }

    /// Ends what a daemon that died left open. Called once, when a daemon starts.
    pub async fn end_leftover_sessions(self: &Arc<Self>) -> Vec<CleanupFailure> {
        let records = match self.ledger.records() {
            Ok(records) => records,
            Err(error) => return vec![CleanupFailure::new("appium sessions", error.code, error.message)],
        };
        let mut endings = Vec::new();
        for record in records {
            let Some(session_id) = record.session_id.clone() else {
                let wait = Duration::from_secs(record.idle_limit_seconds);
                locked(&self.states).blocked.insert(record.device_id, monotonic_deadline(wait, self.clock.now()));
                self.forget(&record.attempt);
                continue;
            };
            let client = self.registry.stored_server(&record.server).and_then(|server| client(&server, Vec::new()));
            match client {
                Ok(client) => endings.push(self.spawn_ending(Ending {
                    client,
                    session_id,
                    attempt: record.attempt,
                    idle_limit: Duration::from_secs(record.idle_limit_seconds),
                })),
                Err(error) => {
                    LOG.debug(
                        "A leftover session's server is no longer saved",
                        &[("error.type", LogValue::error(&error))],
                    );
                    self.forget(&record.attempt);
                }
            }
        }
        let mut failures = Vec::new();
        for ending in endings {
            failures.extend(finished(ending).await);
        }
        failures
    }

    fn session(&self, device_id: &DeviceId) -> Option<Arc<FarmSession>> {
        match locked(&self.states).devices.get(device_id) {
            Some(DeviceState::Open(session)) => Some(session.clone()),
            _ => None,
        }
    }

    pub(crate) fn ended_by_server(self: &Arc<Self>, session: &FarmSession) {
        if self.close(session, SessionEnd::EndedByServer) {
            self.forget(&session.attempt);
        }
    }

    pub(crate) fn ended_idle(self: &Arc<Self>, session: &Arc<FarmSession>) {
        if self.close(session, SessionEnd::Idle) {
            // Detached: it runs to its end whoever drops what.
            drop(self.spawn_ending(ending(session)));
        }
    }

    /// Turns the device off if `session` is still the one it has.
    fn close(&self, session: &FarmSession, end: SessionEnd) -> bool {
        let closed = {
            let mut states = locked(&self.states);
            let current = matches!(states.devices.get(&session.device_id),
                Some(DeviceState::Open(open)) if open.session_id == session.session_id);
            if current {
                session.mark_ended(end);
                states.devices.insert(session.device_id.clone(), DeviceState::Stopped(end));
            }
            current
        };
        if closed {
            self.changes.notify_all();
        }
        closed
    }

    fn forget(&self, attempt: &str) {
        if let Err(error) = self.ledger.remove(attempt) {
            LOG.debug("A closed session stays recorded", &[("error.type", LogValue::error(&error))]);
        }
    }

    /// Ends a session. The answer is the first try's; after a failed one it keeps trying, with the
    /// session still recorded, until the server's idle limit has passed anyway.
    fn spawn_ending(self: &Arc<Self>, ending: Ending) -> oneshot::Receiver<Option<CleanupFailure>> {
        let host = self.clone();
        let (first, answered) = oneshot::channel();
        tokio::spawn(async move {
            let give_up = monotonic_deadline(ending.idle_limit, host.clock.now());
            let path = format!("session/{}", ending.session_id);
            let mut first = Some(first);
            loop {
                let failed = match ending.client.request(Method::DELETE, &path, None, ENDING_REQUEST_LIMIT).await {
                    Ok(_) => None,
                    Err(failure) if failure.is_session_gone() => None,
                    Err(failure) => Some(trail_error(&failure, "session end", Effect::Read)),
                };
                if let Some(first) = first.take() {
                    let failure = failed
                        .as_ref()
                        .map(|error| CleanupFailure::new("appium session", error.code, error.message.clone()));
                    // Nobody has to be waiting.
                    let _ = first.send(failure);
                }
                let Some(error) = failed else { break };
                if host.clock.now() >= give_up {
                    LOG.debug("Giving up on ending a session", &[("error.type", LogValue::error(&error))]);
                    break;
                }
                LOG.debug("Ending a session again later", &[("error.type", LogValue::error(&error))]);
                host.clock.sleep_for(ENDING_RETRY).await;
            }
            host.forget(&ending.attempt);
        });
        answered
    }

    /// Removes a saved device, which has to be off: a session with no saved device could not be
    /// stopped.
    pub fn remove_device(&self, device_id: &DeviceId) -> TrailResult<AppiumDevice> {
        let states = locked(&self.states);
        if matches!(states.devices.get(device_id), Some(DeviceState::Opening(_) | DeviceState::Open(_))) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Stop this device before removing it.")
                .detail("deviceId", device_id.as_str()));
        }
        // Held while removing, so no start slips in between.
        let removed = self.registry.remove_device(device_id);
        drop(states);
        removed
    }

    fn descriptor(&self, device: &AppiumDevice) -> TrailResult<DeviceDescriptor> {
        let platform = match device.device_id.namespace().platform() {
            DevicePlatform::Ios => "iOS",
            DevicePlatform::Android => "Android",
        };
        let runtime = device.os_version.as_ref().map_or_else(|| platform.to_owned(), |v| format!("{platform} {v}"));
        let (state, boot_identity, end) = match locked(&self.states).devices.get(&device.device_id) {
            None => (DeviceObservedState::Stopped, None, None),
            Some(DeviceState::Stopped(end)) => (DeviceObservedState::Stopped, None, Some(*end)),
            Some(DeviceState::Opening(_)) => (DeviceObservedState::Transitioning, None, None),
            Some(DeviceState::Open(session)) => (DeviceObservedState::Started, Some(session.session_id.clone()), None),
        };
        let mut init =
            DeviceDescriptorInit::new(device.device_id.clone(), device.name.clone(), runtime, state, self.clock.now());
        init.model_name.clone_from(&device.model);
        init.boot_identity = boot_identity;
        init.diagnostic = end.filter(|end| *end != SessionEnd::Stopped).map(diagnostic);
        init.is_known = true;
        init.is_plugged_in_here = device.device_id.namespace().environment() == DeviceEnvironment::Physical
            && self.registry.is_on_this_computer(&device.server);
        DeviceDescriptor::new(init)
    }

    async fn start(self: &Arc<Self>, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        let device = self.registry.device(device_id)?;
        let server = self.registry.stored_server(&device.server)?;
        let client = client(&server, private_values(&device))?;
        let attempt = uuid::Uuid::new_v4().to_string();
        let already = {
            let mut states = locked(&self.states);
            if states.blocked.get(device_id).is_some_and(|until| *until > self.clock.now()) {
                return Err(TrailError::new(
                    TrailErrorCode::DeviceNotReady,
                    "The server never answered the last request to start this device, so a session may still be \
                     running there. Try again after the device's idle limit, or end it on the server.",
                )
                .retryable(true));
            }
            match states.devices.get(device_id) {
                Some(DeviceState::Open(_)) => true,
                Some(DeviceState::Opening(_)) => {
                    return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "This device is already starting.")
                        .retryable(true));
                }
                _ => {
                    states.blocked.remove(device_id);
                    states.devices.insert(device_id.clone(), DeviceState::Opening(attempt.clone()));
                    false
                }
            }
        };
        if !already {
            self.changes.notify_all();
            self.open(&device, client, attempt).await?;
        }
        Ok(DeviceStartResult { device: self.descriptor(&device)?, already_started: already })
    }

    async fn open(
        self: &Arc<Self>,
        device: &AppiumDevice,
        client: Arc<WebDriverClient>,
        attempt: String,
    ) -> TrailResult<()> {
        let record = LedgerRecord {
            attempt: attempt.clone(),
            device_id: device.device_id.clone(),
            server: device.server.clone(),
            idle_limit_seconds: device.idle_limit_seconds,
            session_id: None,
        };
        if let Err(error) = self.ledger.add(record) {
            self.abandon(&device.device_id, &attempt);
            return Err(error);
        }
        let (answer, mut answered) = oneshot::channel();
        let host = self.clone();
        let request = json!({ "capabilities": { "alwaysMatch": capabilities(device), "firstMatch": [{}] } });
        let device = device.clone();
        // Its own task: it ends the session if nobody is left waiting for it.
        let opening = (device.device_id.clone(), attempt.clone());
        tokio::spawn(async move {
            let result = host.request_session(&device, client, &attempt, &request).await;
            if answer.send(result).is_err() {
                LOG.debug("A session was answered after the start gave up", &[]);
            }
        });
        let limit = self.clock.sleep_for(OPENING_LIMIT);
        tokio::select! {
            biased;
            result = &mut answered => result.unwrap_or_else(|_| {
                Err(TrailError::new(TrailErrorCode::Internal, "Opening the session stopped unexpectedly."))
            }),
            () = limit => {
                self.abandon(&opening.0, &opening.1);
                Err(TrailError::new(
                    TrailErrorCode::Timeout,
                    "The server did not give a session in time. If it does later, Trail ends it.",
                )
                .retryable(true))
            }
        }
    }

    async fn request_session(
        self: &Arc<Self>,
        device: &AppiumDevice,
        client: Arc<WebDriverClient>,
        attempt: &str,
        request: &Value,
    ) -> TrailResult<()> {
        let device_id = &device.device_id;
        let idle_limit = Duration::from_secs(device.idle_limit_seconds);
        let answer = client.request(Method::POST, "session", Some(request), OPENING_REQUEST_LIMIT).await;
        let session_id = match answer {
            Ok(value) => value.get("sessionId").and_then(Value::as_str).map(str::to_owned),
            Err(failure) => {
                if matches!(failure, WebDriverFailure::NoAnswer { .. }) {
                    let until = monotonic_deadline(idle_limit, self.clock.now());
                    let mut states = locked(&self.states);
                    let replaced = match states.devices.get(device_id) {
                        Some(DeviceState::Open(_)) => true,
                        Some(DeviceState::Opening(current)) => current != attempt,
                        _ => false,
                    };
                    if !replaced {
                        states.blocked.insert(device_id.clone(), until);
                    }
                }
                self.forget(attempt);
                self.abandon(device_id, attempt);
                return Err(opening_error(&failure));
            }
        };
        let Some(session_id) = session_id.filter(|id| is_path_segment(id)) else {
            self.forget(attempt);
            self.abandon(device_id, attempt);
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The server answered without a session ID. Check that the address is an Appium server.",
            ));
        };
        // Recorded before anything uses it.
        let recorded = self.ledger.opened(attempt, &session_id);
        let session =
            FarmSession::new(self, device_id.clone(), session_id, attempt.to_owned(), idle_limit, client.clone());
        let wanted = recorded.is_ok() && {
            let mut states = locked(&self.states);
            let wanted = matches!(states.devices.get(device_id),
                Some(DeviceState::Opening(current)) if current == attempt);
            if wanted {
                states.devices.insert(device_id.clone(), DeviceState::Open(session.clone()));
            }
            wanted
        };
        if !wanted {
            session.mark_ended(SessionEnd::Stopped);
            drop(self.spawn_ending(ending(&session)));
            self.abandon(device_id, attempt);
            return recorded.and_then(|()| Err(SessionEnd::Stopped.error()));
        }
        self.changes.notify_all();
        Ok(())
    }

    /// Gives up on an opening, leaving the device off.
    fn abandon(&self, device_id: &DeviceId, attempt: &str) {
        let abandoned = {
            let mut states = locked(&self.states);
            let current = matches!(states.devices.get(device_id),
                Some(DeviceState::Opening(current)) if current == attempt);
            if current {
                states.devices.insert(device_id.clone(), DeviceState::Stopped(SessionEnd::Stopped));
            }
            current
        };
        if abandoned {
            self.changes.notify_all();
        }
    }

    /// Ends the session of a device, if it has one, and waits for the server.
    async fn stop(self: &Arc<Self>, device_id: &DeviceId) -> Option<(bool, Option<CleanupFailure>)> {
        let session = {
            let mut states = locked(&self.states);
            match states.devices.insert(device_id.clone(), DeviceState::Stopped(SessionEnd::Stopped)) {
                Some(DeviceState::Open(session)) => Some(session),
                Some(DeviceState::Opening(_)) => None,
                _ => return None,
            }
        };
        self.changes.notify_all();
        let Some(session) = session else { return Some((false, None)) };
        session.mark_ended(SessionEnd::Stopped);
        Some((false, finished(self.spawn_ending(ending(&session))).await))
    }
}

async fn finished(ending: oneshot::Receiver<Option<CleanupFailure>>) -> Option<CleanupFailure> {
    ending.await.unwrap_or_else(|_| {
        Some(CleanupFailure::new("appium session", TrailErrorCode::Internal, "Ending the session stopped."))
    })
}

fn ending(session: &FarmSession) -> Ending {
    Ending {
        client: session.client.clone(),
        session_id: session.session_id.clone(),
        attempt: session.attempt.clone(),
        idle_limit: session.idle_limit,
    }
}

/// The ID goes into request paths, so it may hold nothing that changes one.
fn is_path_segment(id: &str) -> bool {
    !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_'))
}

/// What a server might echo back and no message may show: the app's address and what the person
/// put in the extra capabilities.
fn private_values(device: &AppiumDevice) -> Vec<String> {
    /// Shorter words of ordinary options would blank out unrelated text.
    const SHORTEST_ORDINARY: usize = 8;
    const SHORTEST_SECRET: usize = 3;
    fn collect(value: &Value, secret: bool, found: &mut Vec<String>) {
        match value {
            Value::String(text) if text.len() >= if secret { SHORTEST_SECRET } else { SHORTEST_ORDINARY } => {
                found.push(text.clone());
            }
            Value::Number(number) if secret && number.to_string().len() >= SHORTEST_SECRET => {
                found.push(number.to_string());
            }
            Value::Array(values) => values.iter().for_each(|value| collect(value, secret, found)),
            Value::Object(entries) => {
                for (key, value) in entries {
                    let key = key.to_lowercase();
                    let named = ["pass", "key", "token", "secret", "pin", "auth"].iter().any(|m| key.contains(m));
                    collect(value, secret || named, found);
                }
            }
            _ => {}
        }
    }
    let mut found: Vec<String> = device.app.iter().cloned().collect();
    collect(&Value::Object(device.capabilities.clone()), false, &mut found);
    found
}

fn client(server: &StoredServer, private: Vec<String>) -> TrailResult<Arc<WebDriverClient>> {
    let unusable = || {
        TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The saved server's address or key cannot be used. Save the server again.",
        )
    };
    let url = Url::parse(&server.url).map_err(|_| unusable())?;
    WebDriverClient::new(&url, server.credentials(), private).map(Arc::new).ok_or_else(unusable)
}

fn opening_error(failure: &WebDriverFailure) -> TrailError {
    match failure {
        WebDriverFailure::Refused { status, message, .. } if !matches!(status, 401 | 403) => {
            TrailError::new(TrailErrorCode::DeviceNotReady, format!("The server could not start a session: {message}"))
        }
        _ => trail_error(failure, "session start", Effect::Read),
    }
}

fn diagnostic(end: SessionEnd) -> SafeDiagnostic {
    SafeDiagnostic::new(TrailErrorCode::DeviceNotReady.as_str(), end.message(), Vec::<DiagnosticField>::new())
}

/// What Trail asks for, then what the person added, which wins.
fn capabilities(device: &AppiumDevice) -> Map<String, Value> {
    let ios = device.device_id.namespace().platform() == DevicePlatform::Ios;
    let mut capabilities = Map::new();
    let mut set = |key: &str, value: Value| {
        capabilities.insert(key.to_owned(), value);
    };
    set("platformName", if ios { "iOS" } else { "Android" }.into());
    set("appium:automationName", if ios { "XCUITest" } else { "UiAutomator2" }.into());
    for (key, value) in [
        ("appium:deviceName", &device.model),
        ("appium:platformVersion", &device.os_version),
        ("appium:app", &device.app),
    ] {
        if let Some(value) = value {
            set(key, value.as_str().into());
        }
    }
    set("appium:newCommandTimeout", (device.idle_limit_seconds + SERVER_IDLE_MARGIN_SECONDS).into());
    // Trail waits for the screen to settle itself; a driver waiting too only adds its limit.
    if ios {
        // Only zero turns these off. With any other value, an app that keeps animating makes the driver
        // write a diagnostic report of it, for up to a minute, on any read, touch or launch.
        set("appium:waitForIdleTimeout", json!(0));
        set("appium:settings[animationCoolOffTimeout]", json!(0));
        // The driver spends most of a screen read on these two, and Trail uses neither.
        set("appium:settings[pageSourceExcludedAttributes]", json!("visible,accessible"));
        set("appium:settings[respectSystemAlerts]", json!(true));
    } else {
        set("appium:settings[waitForIdleTimeout]", json!(500));
        // The keyboard is a window of its own, and it covers what a touch may be aimed at.
        set("appium:settings[enableMultiWindows]", json!(true));
    }
    capabilities.extend(device.capabilities.clone());
    capabilities
}

/// The adapter of one Appium namespace.
pub struct AppiumSessionAdapter {
    namespace: DeviceNamespace,
    host: Arc<AppiumHost>,
}

impl AppiumSessionAdapter {
    fn device(&self, device_id: &DeviceId) -> TrailResult<AppiumDevice> {
        if device_id.namespace() != self.namespace {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "No saved Appium device has this ID.")
                .detail("deviceId", device_id.as_str()));
        }
        self.host.registry.device(device_id)
    }
}

impl Capabilities for AppiumSessionAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for AppiumSessionAdapter {
    fn adapter_id(&self) -> String {
        self.namespace.as_str().to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.host
            .registry
            .devices()?
            .iter()
            .filter(|device| device.device_id.namespace() == self.namespace)
            .map(|device| self.host.descriptor(device))
            .collect()
    }
}

#[async_trait]
impl SessionAdapter for AppiumSessionAdapter {
    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.host.descriptor(&self.device(device_id)?)
    }

    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        Some(match locked(&self.host.states).devices.get(device_id) {
            Some(DeviceState::Open(_)) => DeviceObservedState::Started,
            Some(DeviceState::Opening(_)) => DeviceObservedState::Transitioning,
            _ => DeviceObservedState::Stopped,
        })
    }

    async fn live_unavailability(&self, device_id: &DeviceId) -> Option<SafeDiagnostic> {
        match locked(&self.host.states).devices.get(device_id) {
            Some(DeviceState::Stopped(end)) => Some(diagnostic(*end)),
            _ => None,
        }
    }

    async fn live_stop_reason(&self, device_id: &DeviceId) -> Option<TrailError> {
        match locked(&self.host.states).devices.get(device_id) {
            Some(DeviceState::Stopped(end)) => Some(end.error()),
            _ => None,
        }
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.device(device_id)?;
        self.host.start(device_id).await
    }

    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        let device = self.device(device_id)?;
        let stopped = self.host.stop(device_id).await;
        if let Some((_, Some(failure))) = &stopped {
            return Err(TrailError::new(failure.code, failure.message.clone()));
        }
        Ok(DeviceStopResult { device: self.host.descriptor(&device)?, already_stopped: stopped.is_none() })
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        _: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let session = self.host.session(&token.device_id).filter(|session| {
            device.device_id == token.device_id
                && token.device_id.namespace() == self.namespace
                && session.session_id == token.boot_identity
        });
        match session {
            Some(session) => Ok(Arc::new(AppiumConnection::new(session, token.ordinal))),
            None => Err(SessionSetupFailure { error: SessionEnd::Stopped.error(), resource_absence_proven: true }),
        }
    }

    /// A Trail generation holds nothing on the server: the farm session is the device being on.
    async fn recover_session_absence(&self, _: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        let open: Vec<DeviceId> = locked(&self.host.states)
            .devices
            .keys()
            .filter(|device_id| device_id.namespace() == self.namespace)
            .cloned()
            .collect();
        let mut failures = Vec::new();
        for device_id in open {
            failures.extend(self.host.stop(&device_id).await.and_then(|(_, failure)| failure));
        }
        failures
    }
}
