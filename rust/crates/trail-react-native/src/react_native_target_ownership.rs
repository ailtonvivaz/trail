use crate::cdp_connection::{CdpConnection, CdpError, CdpSession};
use crate::log::LOG;
use crate::react_native_models::MetroTarget;
use async_trait::async_trait;
use futures_util::StreamExt;
use futures_util::future::BoxFuture;
use futures_util::stream::FuturesUnordered;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;
use trail_base::{ContinuousRuntimeClock, DeviceId, EventStream, OnDrop, SharedClock, TrailResult};
use trail_logging::LogValue;

/// The line a log challenge writes: `trail-probe-` and 16 hex digits. It lands in the app's native
/// log, which Trail also shows (live in the Desktop's Logs on a moto g54), so every log Trail hands
/// out leaves it out; only the challenge reads it.
pub struct ReactNativeOwnershipMarker;

impl ReactNativeOwnershipMarker {
    pub(crate) const PREFIX: &'static str = "trail-probe-";

    pub(crate) fn make() -> String {
        let mut bytes = [0_u8; 8];
        if let Err(error) = getrandom::fill(&mut bytes) {
            // Without randomness a marker is still Trail's own, only less unique.
            LOG.debug("No randomness for an ownership marker", &[("cause", LogValue::private(&error))]);
        }
        bytes.iter().fold(Self::PREFIX.to_owned(), |marker, byte| format!("{marker}{byte:02x}"))
    }

    pub fn is_marker(message: &str) -> bool {
        message
            .trim()
            .strip_prefix(Self::PREFIX)
            .is_some_and(|nonce| nonce.chars().count() == 16 && nonce.chars().all(|c| c.is_ascii_hexdigit()))
    }
}

/// Writes a marker to a React Native app's native log through one of its Metro targets.
#[async_trait]
pub trait ReactNativeLogMarking: Send + Sync {
    /// True when the app ran the write; false when it could not be asked (no session, no hook).
    async fn write_marker(&self, marker: &str, target: &MetroTarget, origin: &str) -> bool;
}

/// `Runtime.evaluate` of React Native's own `nativeLoggingHook(marker, info)`: the line goes to the
/// platform log (iOS `os_log` subsystem `com.facebook.react.log`, category `javascript`; Android
/// logcat `ReactNativeJS`) and, unlike `console.log`, never to the JavaScript console that React
/// Native DevTools and Trail's JavaScript logs read. Checked live with two iPhones on one
/// Metro: each marker reached only its own iPhone's log, in under a second.
///
/// Opened only on a target that allows several debuggers, so it never takes the app from React
/// Native DevTools.
#[derive(Debug, Clone, Copy, Default)]
pub struct CdpReactNativeLogMarker;

impl CdpReactNativeLogMarker {
    pub(crate) fn expression(marker: &str) -> String {
        // The marker is Trail's own `trail-probe-<hex>` (letters, digits, `-`): a plain literal.
        let literal: String = marker.chars().filter(|c| c.is_ascii_alphanumeric() || *c == '-').collect();
        format!(
            "(()=>{{const h=globalThis.nativeLoggingHook;if(typeof h!==\"function\")return false;h(\"{literal}\",1);return true}})()"
        )
    }

    async fn evaluate(connection: &CdpConnection, marker: &str) -> Result<bool, CdpError> {
        let params = json!({ "expression": Self::expression(marker), "returnByValue": true });
        let result = connection.call("Runtime.evaluate", params).await?;
        match result.get("result").filter(|result| result.is_object()) {
            Some(result) => Ok(result.get("value").and_then(Value::as_bool) == Some(true)),
            None => Err(CdpError::Malformed("Runtime.evaluate result".into())),
        }
    }
}

#[async_trait]
impl ReactNativeLogMarking for CdpReactNativeLogMarker {
    async fn write_marker(&self, marker: &str, target: &MetroTarget, origin: &str) -> bool {
        if !target.capabilities.supports_multiple_debuggers {
            return false;
        }
        let connection = match CdpConnection::open(target, origin) {
            Ok(connection) => connection,
            Err(error) => {
                LOG.debug(
                    "Ownership marker session not opened",
                    &[("target", LogValue::private(&target.id)), ("cause", LogValue::private(&error))],
                );
                return false;
            }
        };
        let written = match Self::evaluate(&connection, marker).await {
            Ok(written) => {
                if !written {
                    LOG.debug(
                        "Ownership marker not written: no nativeLoggingHook",
                        &[("target", LogValue::private(&target.id))],
                    );
                }
                written
            }
            Err(error) => {
                LOG.debug(
                    "Ownership marker not written",
                    &[("target", LogValue::private(&target.id)), ("cause", LogValue::private(&error))],
                );
                false
            }
        };
        connection.close().await;
        written
    }
}

pub type CloseReactNativeDeviceLog = Arc<dyn Fn() -> BoxFuture<'static, ()> + Send + Sync>;

/// The selected app's log on the device being matched, opened for one ownership challenge.
pub struct ReactNativeDeviceLog {
    /// Each log line's message.
    pub messages: EventStream<TrailResult<String>>,
    pub close: CloseReactNativeDeviceLog,
}

impl ReactNativeDeviceLog {
    pub fn new<F>(messages: EventStream<TrailResult<String>>, close: impl Fn() -> F + Send + Sync + 'static) -> Self
    where
        F: Future<Output = ()> + Send + 'static,
    {
        Self { messages, close: Arc::new(move || Box::pin(close())) }
    }
}

pub type OpenReactNativeDeviceLog =
    Arc<dyn Fn() -> BoxFuture<'static, TrailResult<ReactNativeDeviceLog>> + Send + Sync>;

/// What a physical device brings to prove which Metro target runs on it.
#[derive(Clone)]
pub struct ReactNativeOwnershipProof {
    pub device_id: DeviceId,
    pub open_log: OpenReactNativeDeviceLog,
}

impl ReactNativeOwnershipProof {
    pub fn new<F>(device_id: DeviceId, open_log: impl Fn() -> F + Send + Sync + 'static) -> Self
    where
        F: Future<Output = TrailResult<ReactNativeDeviceLog>> + Send + 'static,
    {
        Self { device_id, open_log: Arc::new(move || Box::pin(open_log())) }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ReactNativeOwnershipOutcome {
    Owned(MetroTarget),
    /// Every candidate was proven to run on another device.
    NotHere,
    /// Some candidate could not be challenged, or more than one claims this device.
    Unproven,
}

struct Absence {
    device_id: DeviceId,
    /// Nanoseconds of the runtime clock.
    until: u64,
}

#[derive(Default)]
struct OwnershipState {
    owners: HashMap<String, DeviceId>,
    owner_order: VecDeque<String>,
    absences: HashMap<String, Vec<Absence>>,
}

struct ChallengeResult {
    owner: Option<MetroTarget>,
    /// Ids of the targets whose app ran the marker write.
    written: HashSet<String>,
}

/// Which device each React Native app instance (`MetroTarget::instance_key`) runs on, as proven by
/// a log challenge (not a name/screen/model fingerprint):
/// Trail writes `trail-probe-<nonce>` through each candidate target and watches this device's own
/// log; the target whose marker shows up runs here.
///
/// A proof is remembered per `logicalDeviceId` under its Metro, which outlives reloads and
/// relaunches, so each instance is challenged once; an instance proven to run on another device is
/// never this one's. A marker that never reached this device's log proves nothing: live, a daemon
/// that had just opened an iPhone's Session missed its own app's marker for 3 s. So an unanswered
/// challenge is `Unproven` (Trail does not guess), and the device waits `retry_after` before
/// challenging those targets again, so a status poll does not challenge every beat.
pub struct ReactNativeTargetOwnership {
    marker: Arc<dyn ReactNativeLogMarking>,
    deadline: Duration,
    rewrites: Vec<Duration>,
    retry_after: Duration,
    clock: SharedClock,
    state: Mutex<OwnershipState>,
}

impl Default for ReactNativeTargetOwnership {
    fn default() -> Self {
        Self::new(Arc::new(CdpReactNativeLogMarker), ContinuousRuntimeClock::shared())
    }
}

const CAPACITY: usize = 128;

impl ReactNativeTargetOwnership {
    pub fn new(marker: Arc<dyn ReactNativeLogMarking>, clock: SharedClock) -> Self {
        Self::with_timing(
            marker,
            clock,
            Duration::from_secs(4),
            vec![Duration::from_secs(1), Duration::from_millis(2_500)],
            Duration::from_secs(10),
        )
    }

    pub fn with_timing(
        marker: Arc<dyn ReactNativeLogMarking>,
        clock: SharedClock,
        deadline: Duration,
        rewrites: Vec<Duration>,
        retry_after: Duration,
    ) -> Self {
        Self { marker, deadline, rewrites, retry_after, clock, state: Mutex::default() }
    }

    fn lock(&self) -> MutexGuard<'_, OwnershipState> {
        // Every change is complete under one lock, so a panic cannot leave it half changed.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// The candidate that runs on the proof's device, challenging the ones not known yet.
    pub async fn owner(
        &self,
        candidates: &[MetroTarget],
        proof: &ReactNativeOwnershipProof,
        origin: &str,
    ) -> ReactNativeOwnershipOutcome {
        let device = &proof.device_id;
        let now = self.clock.now();
        let unknown: Vec<MetroTarget> = {
            let state = self.lock();
            let owner = |target: &MetroTarget| {
                Self::owner_key(target, origin).and_then(|key| state.owners.get(&key))
            };
            let mine: Vec<&MetroTarget> = candidates.iter().filter(|target| owner(target) == Some(device)).collect();
            match mine.as_slice() {
                [only] => return ReactNativeOwnershipOutcome::Owned((*only).clone()),
                [] => {}
                _ => return ReactNativeOwnershipOutcome::Unproven,
            }
            // Proven to run on another device: never this one's.
            let open: Vec<&MetroTarget> = candidates.iter().filter(|target| owner(target).is_none()).collect();
            if open.is_empty() {
                return ReactNativeOwnershipOutcome::NotHere;
            }
            open.into_iter()
                .filter(|target| {
                    !state.absences.get(&Self::absence_key(target, origin)).is_some_and(|absences| {
                        absences.iter().any(|absence| absence.device_id == *device && absence.until > now)
                    })
                })
                .cloned()
                .collect()
        };
        if unknown.is_empty() {
            return ReactNativeOwnershipOutcome::Unproven;
        }

        let result = self.challenge(&unknown, proof, origin).await;
        if let Some(proven) = result.owner {
            // Without a logical device id the page id may name another device's app after a Metro
            // restart: such a proof holds for this answer only.
            if let Some(key) = Self::owner_key(&proven, origin) {
                self.remember_owner(device.clone(), key);
            }
            return ReactNativeOwnershipOutcome::Owned(proven);
        }
        let retry = u64::try_from(self.retry_after.as_nanos()).unwrap_or(u64::MAX);
        let until = self.clock.now().saturating_add(retry);
        for target in &unknown {
            self.remember_absence(Self::absence_key(target, origin), device.clone(), until);
        }
        ReactNativeOwnershipOutcome::Unproven
    }

    async fn challenge(
        &self,
        targets: &[MetroTarget],
        proof: &ReactNativeOwnershipProof,
        origin: &str,
    ) -> ChallengeResult {
        let mut result = ChallengeResult { owner: None, written: HashSet::new() };
        let mut log = match (proof.open_log)().await {
            Ok(log) => log,
            Err(error) => {
                LOG.debug(
                    "Ownership challenge without a device log",
                    &[
                        ("device", LogValue::private(proof.device_id.as_str())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                return result;
            }
        };
        // A challenge given up half way still gives the log back.
        let abandoned = {
            let close = log.close.clone();
            OnDrop::new(move || {
                if let Ok(runtime) = tokio::runtime::Handle::try_current() {
                    runtime.spawn(close());
                }
            })
        };
        let markers: HashMap<String, &MetroTarget> =
            targets.iter().map(|target| (ReactNativeOwnershipMarker::make(), target)).collect();
        {
            let device = &proof.device_id;
            let messages = &mut log.messages;
            // Watches the device's log for any marker.
            let watch = async {
                while let Some(message) = messages.next().await {
                    match message {
                        Ok(message) => {
                            if let Some(found) = markers.keys().find(|marker| message.contains(marker.as_str())) {
                                return Some(found.clone());
                            }
                        }
                        Err(error) => {
                            LOG.debug(
                                "Ownership challenge log ended",
                                &[
                                    ("device", LogValue::private(device.as_str())),
                                    ("cause", LogValue::error(&error)),
                                ],
                            );
                            break;
                        }
                    }
                }
                None
            };
            // Writes every marker, and again in case the log was not flowing yet.
            let writes = async {
                let mut written = HashSet::new();
                let start = self.clock.now();
                for round in 0..=self.rewrites.len() {
                    if round > 0 {
                        let after = u64::try_from(self.rewrites[round - 1].as_nanos()).unwrap_or(u64::MAX);
                        self.clock.sleep_until(start.saturating_add(after)).await;
                    }
                    let mut round_writes: FuturesUnordered<_> = markers
                        .iter()
                        .map(|(text, target)| async move {
                            (target.id.clone(), self.marker.write_marker(text, target, origin).await)
                        })
                        .collect();
                    while let Some((id, ok)) = round_writes.next().await {
                        if ok {
                            written.insert(id);
                        }
                    }
                }
                written
            };
            let deadline = self.clock.sleep_for(self.deadline);
            tokio::pin!(watch, writes, deadline);
            let mut writes_done = false;
            loop {
                tokio::select! {
                    biased;
                    seen = &mut watch => {
                        // One device runs one instance of the app: the first marker seen settles it.
                        result.owner = seen.as_ref().and_then(|text| markers.get(text).map(|target| (*target).clone()));
                        match &result.owner {
                            Some(owner) => { result.written.insert(owner.id.clone()); }
                            // Keep meaning "could not run": the writes are cut off.
                            None if !writes_done => result.written.clear(),
                            None => {}
                        }
                        break;
                    }
                    written = &mut writes, if !writes_done => {
                        writes_done = true;
                        let none = written.is_empty();
                        result.written.extend(written);
                        if none {
                            break;
                        }
                    }
                    () = &mut deadline => {
                        if !writes_done {
                            result.written.clear();
                        }
                        break;
                    }
                }
            }
        }
        abandoned.disarm();
        (log.close)().await;
        LOG.debug(
            "Ownership challenge",
            &[
                ("device", LogValue::private(proof.device_id.as_str())),
                ("candidates", LogValue::public(targets.len())),
                ("written", LogValue::public(result.written.len())),
                ("owned", LogValue::public(result.owner.is_some())),
            ],
        );
        result
    }

    fn remember_owner(&self, device: DeviceId, key: String) {
        let mut state = self.lock();
        state.absences.remove(&key);
        if state.owners.insert(key.clone(), device).is_none() {
            state.owner_order.push_back(key);
        }
        while state.owner_order.len() > CAPACITY {
            if let Some(oldest) = state.owner_order.pop_front() {
                state.owners.remove(&oldest);
            }
        }
    }

    fn remember_absence(&self, key: String, device: DeviceId, until: u64) {
        let now = self.clock.now();
        let mut state = self.lock();
        let list = state.absences.entry(key).or_default();
        list.retain(|absence| absence.device_id != device && absence.until > now);
        list.push(Absence { device_id: device, until });
        if state.absences.len() > CAPACITY {
            let stale = state
                .absences
                .iter()
                .find(|(_, list)| list.iter().all(|absence| absence.until <= now))
                .map(|(key, _)| key.clone());
            if let Some(stale) = stale {
                state.absences.remove(&stale);
            }
        }
    }

    /// One app instance on one device as one Metro lists it: React Native's `logicalDeviceId`
    /// (stable across reloads, unique per device) under that Metro's origin.
    pub(crate) fn owner_key(target: &MetroTarget, origin: &str) -> Option<String> {
        target.logical_device_id.as_ref().map(|id| format!("{origin}|{id}"))
    }

    pub(crate) fn absence_key(target: &MetroTarget, origin: &str) -> String {
        format!("{origin}|{}", target.instance_key())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Only Trail's exact marker line is recognised, to leave it out of the logs Trail shows.
    #[test]
    fn marker_recognised() {
        let marker = ReactNativeOwnershipMarker::make();
        assert!(ReactNativeOwnershipMarker::is_marker(&marker));
        assert!(ReactNativeOwnershipMarker::is_marker(" trail-probe-b5382d267624a0d6\n"));
        assert!(!ReactNativeOwnershipMarker::is_marker("trail-probe-b5382d26"));
        assert!(!ReactNativeOwnershipMarker::is_marker("user said trail-probe-b5382d267624a0d6"));
        assert!(!ReactNativeOwnershipMarker::is_marker("trail-probe-zzzzzzzzzzzzzzzz"));
    }

    /// The marker goes through React Native's logging hook, never the JavaScript console.
    #[test]
    fn marker_expression() {
        let expression = CdpReactNativeLogMarker::expression("trail-probe-0a1b");
        assert!(expression.contains("nativeLoggingHook"));
        assert!(expression.contains("\"trail-probe-0a1b\""));
        assert!(!expression.contains("console"));
    }
}
