//! What is on a device's screen: its trees, and what stands between the user and the app.
//!
//! Each topic is the same finite read its REST route does, run once per shared observation through a
//! Session the daemon's observer leases only for the length of each read, and read again when the
//! screen may have changed:
//!
//! - Android Emulator: on the Runner's accessibility-event push (`runner.ui.changed`).
//! - iOS Simulator: on every framebuffer frame SimulatorKit reports (it reports only redraws).

use std::collections::HashSet;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_api as api;
use trail_base::{
    Buffering, DeviceEnvironment, DeviceId, DeviceNamespace, EventStream, OwnedTask, TrailError, TrailErrorCode,
    TrailResult, event_stream, merged_signals,
};
use trail_daemon_application::{DaemonApplication, OBSERVER_CLIENT_INSTANCE_ID};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionClientKind::Daemon;
use trail_runtime::{PerceptionRequest, SessionOwnerRequest};
use trail_tools::{AccessibilityTreeDetail, AccessibilityTreeLayer, AccessibilityTreeOptions};

use super::device_topic::{keyed_topic, observer_for, unknown_parameter};
use super::{CORRELATION, VERSION};
use crate::locking::locked;
use crate::observations::{
    ObservationKey, ObservationPollExceptionEntry, ObservationPollExceptions, ObservationTopicDescriptor,
    ObservationTopicRegistry, ObservedValue, OpenDeviceSignals, OpenRecoveries, ReadDevice, SignaledDeviceTopic,
};
use crate::wire::ObservationFailure;

static LOG: Logger = Logger::new(Area::Daemon, "observation-screen");

/// How long a screen topic goes without a read when no signal comes, on a platform that signals
/// screen changes. A net for an event the Runner did not send.
const SCREEN_TREE_SAFETY_INTERVAL: Duration = Duration::from_secs(5);
/// How long a topic of the lock goes without a read when no lock change signal comes: the signal is
/// the source, this read only a net.
const LOCK_SAFETY_INTERVAL: Duration = Duration::from_secs(30);
/// The least time between two reads of what is drawn over the app.
const PROMPT_READ_SPACING: Duration = Duration::from_millis(350);

type Application = Arc<DaemonApplication>;

/// How a topic about what is on screen follows its device: read on the device's change signal where
/// the platform has one, with a safety net, else every `interval`.
struct ScreenTree {
    name: &'static str,
    /// The cadence on a platform with no signal.
    interval: Duration,
    signaled_safety_interval: Duration,
    /// The cadence while the signal's source is down, on a platform that has one.
    unsignaled_interval: Option<Duration>,
    signaled_on: &'static [DeviceNamespace],
    /// Where the reading cannot change while the device runs (no reader there answers anything but a
    /// constant): no timer, only the first read and recoveries.
    constant_on: &'static [DeviceNamespace],
    signaled_read_spacing: Duration,
    /// Names the unsignaled cadence.
    poll_exception: Option<ObservationPollExceptionEntry>,
    signal_operation: &'static str,
}

impl ScreenTree {
    fn new(name: &'static str, interval: Duration, signal_operation: &'static str) -> Self {
        Self {
            name,
            interval,
            signaled_safety_interval: SCREEN_TREE_SAFETY_INTERVAL,
            unsignaled_interval: None,
            signaled_on: &[
                DeviceNamespace::AndroidEmulator,
                DeviceNamespace::IosSimulator,
                DeviceNamespace::IosInstance,
                DeviceNamespace::AndroidInstance,
            ],
            constant_on: &[],
            signaled_read_spacing: Duration::ZERO,
            poll_exception: None,
            signal_operation,
        }
    }

    /// The topic of `key`'s device. `signals` opens the change signal of a platform that has one,
    /// under the observer's lease.
    fn topic<Value, Opening>(
        self,
        key: &ObservationKey,
        signals: impl Fn(DeviceId, SessionOwnerRequest) -> Opening + Send + Sync + 'static,
        recoveries: OpenRecoveries,
        read: ReadDevice<Value>,
    ) -> TrailResult<SignaledDeviceTopic<Value>>
    where
        Value: ObservedValue,
        Opening: Future<Output = TrailResult<EventStream<()>>> + Send + 'static,
    {
        let is_in = |namespaces: &[DeviceNamespace]| {
            key.device_id.as_ref().is_some_and(|device| namespaces.contains(&device.namespace()))
        };
        let signaled = is_in(self.signaled_on);
        let owner = observer_for(Daemon, self.signal_operation, "observation-screen-changes")?;
        let signals: OpenDeviceSignals = if signaled {
            Arc::new(move |device_id, _| {
                let opening = signals(device_id, owner.clone());
                Box::pin(async move { opening.await.map_err(ObservationFailure::from) })
            })
        } else {
            // No signal on this platform: a stream that never signals nor ends, so the interval
            // reads and nothing retries opening a source that does not exist.
            Arc::new(|_, _| Box::pin(async { Ok(merged_signals(Vec::new())) }))
        };
        let safety_interval = match (is_in(self.constant_on), signaled) {
            (true, _) => None,
            (false, true) => Some(self.signaled_safety_interval),
            (false, false) => Some(self.interval),
        };
        let unsignaled_interval = self.unsignaled_interval.filter(|_| signaled);
        Ok(SignaledDeviceTopic {
            unsignaled_interval,
            debounce: Duration::from_millis(50),
            // An animation (or a blinking caret) redraws every frame: never read faster than the
            // topic's own cadence.
            minimum_read_spacing: if signaled { self.signaled_read_spacing } else { Duration::ZERO },
            // The exception is the unsignaled cadence: only where a signal can go down.
            poll_exception: self.poll_exception.filter(|_| unsignaled_interval.is_some()),
            ..SignaledDeviceTopic::new(self.name, safety_interval, signals, recoveries, read)
        })
    }

    /// The topic on the application's own screen change signal.
    fn on_screen_changes<Value, Reading>(
        self,
        application: &Application,
        key: &ObservationKey,
        read: impl Fn(Application, DeviceId) -> Reading + Send + Sync + 'static,
    ) -> TrailResult<SignaledDeviceTopic<Value>>
    where
        Value: ObservedValue,
        Reading: Future<Output = TrailResult<Value>> + Send + 'static,
    {
        let opening = application.clone();
        self.topic(
            key,
            move |device_id, owner| {
                let application = opening.clone();
                async move { application.observe_screen_content_changes(&device_id, &owner).await }
            },
            recoveries(application),
            reading(application, read),
        )
    }
}

fn recoveries(application: &Application) -> OpenRecoveries {
    let application = application.clone();
    Arc::new(move || application.device_reading_recoveries())
}

fn reading<Value, Reading>(
    application: &Application,
    read: impl Fn(Application, DeviceId) -> Reading + Send + Sync + 'static,
) -> ReadDevice<Value>
where
    Reading: Future<Output = TrailResult<Value>> + Send + 'static,
{
    let application = application.clone();
    Arc::new(move |device_id, _| {
        let read = read(application.clone(), device_id);
        Box::pin(async move { read.await.map_err(ObservationFailure::from) })
    })
}

/// `perception` (device, state): `POST /v0/perception-snapshots`, canonical projection. Parameters:
/// `applicationId` (required) and `intervalMs`, the least time between two reads: clamped to
/// 250–2000, 250 when absent. The parameters are part of the shared observation's key, so two
/// clients that send the same ones share one read; a still screen is not read.
pub(super) fn perception(application: &Application) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("perception", move |key| {
        parameters::reject(key, &["applicationId", "intervalMs"])?;
        let interval = parameters::interval(key)?;
        let Some(application_id) = key.parameters.get("applicationId") else {
            return Err(parameters::invalid("applicationId", "The perception topic needs an application."));
        };
        let request = PerceptionRequest::new(application_id.as_str())?;
        let owner = observer_for(Daemon, "perception.snapshot.observe", "observation-perception")?;
        let memory = Arc::new(PerceptionMemory::default());
        ScreenTree {
            signaled_on: &[
                DeviceNamespace::AndroidEmulator,
                DeviceNamespace::IosSimulator,
                DeviceNamespace::IosDevice,
                DeviceNamespace::IosInstance,
                DeviceNamespace::AndroidInstance,
            ],
            signaled_read_spacing: interval,
            poll_exception: Some(ObservationPollExceptions::IOS_DEVICE_SCREEN_TREE),
            ..ScreenTree::new("perception", interval, "perception.snapshot.observe-changes")
        }
        .on_screen_changes(&application, key, move |application, device_id| {
            let (owner, request, memory) = (owner.clone(), request.clone(), memory.clone());
            async move {
                let snapshot = application.capture_perception_snapshot(&device_id, &owner, Some(request)).await?;
                Ok(memory.settle(trail_wire::perception_snapshot(&snapshot, CORRELATION, VERSION)?))
            }
        })
    })
}

/// `accessibilityTree` (device, state): `POST /v0/accessibility-trees`. Parameters: `detail`
/// (`standard` | `full`, default `standard`), `applicationId`, `include` (comma-separated layers, in
/// declaration order) and `intervalMs`, as in [`perception`].
pub(super) fn accessibility_tree(application: &Application) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("accessibilityTree", move |key| {
        parameters::reject(key, &["detail", "applicationId", "include", "intervalMs"])?;
        let interval = parameters::interval(key)?;
        let options = AccessibilityTreeOptions::new(
            parameters::detail(key)?,
            key.parameters.get("applicationId").cloned(),
            parameters::layers(key)?,
        )?;
        let owner = observer_for(Daemon, "tools.accessibility.tree.observe", "observation-accessibility-tree")?;
        // The tree carries no per-read identity (no snapshot id, no capture time): an unchanged screen
        // maps to equal values, which are not sent again.
        ScreenTree {
            signaled_read_spacing: interval,
            ..ScreenTree::new("accessibilityTree", interval, "tools.accessibility.tree.observe-changes")
        }
        .on_screen_changes(&application, key, move |application, device_id| {
            let (owner, options) = (owner.clone(), options.clone());
            async move {
                let tree = application.capture_accessibility_tree(&device_id, &options, &owner).await?;
                trail_wire::accessibility_tree(&tree, CORRELATION, VERSION)
            }
        })
    })
}

/// `screenGate` (device, state): what on screen stands between the user and the app right now, in one
/// value. `protectedScreen` (a secure window, the lock screen's credential entry, a credential
/// confirmation), `deviceLock` (the lock holding the Session back) and `biometricPrompt` (a face or
/// fingerprint sheet) are its parts, each a reading of the finite read its REST route does, each with
/// its own source; the topic sends the whole object when any part changes. Each read runs under a
/// finite lease the daemon's own observer owns and releases at once: the observation never takes the
/// device over, starts it or starts a Runner.
pub(super) fn screen_gate(application: &Application) -> ObservationTopicDescriptor {
    ObservationTopicRegistry::composite_device_topic(
        "screenGate",
        vec![
            ("biometricPrompt".to_owned(), biometric_prompt(application)),
            ("deviceLock".to_owned(), device_lock(application)),
            ("protectedScreen".to_owned(), protected_screen(application)),
        ],
    )
}

/// `POST /v0/protected-screens`. On the Android Emulator (`dumpsys window`, the only platform with a
/// reader) it is read when the screen may have changed: a protected window, the keyguard or the
/// bouncer coming up is a window change the Runner pushes. A locked Android Emulator has no Runner, so
/// no screen signal: the keyguard, the bouncer and the unlock are read every second until the Runner
/// (and its signal) is back. A physical Android device is read on its lock change signal and on the
/// same window change. The iOS Simulator has no protected screen reader: its answer is a constant.
fn protected_screen(application: &Application) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("protectedScreen", move |key| {
        let opening = application.clone();
        ScreenTree {
            signaled_safety_interval: LOCK_SAFETY_INTERVAL,
            unsignaled_interval: Some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER.interval),
            signaled_on: &[DeviceNamespace::AndroidEmulator, DeviceNamespace::AndroidDevice],
            constant_on: &[
                DeviceNamespace::IosSimulator,
                DeviceNamespace::IosInstance,
                DeviceNamespace::AndroidInstance,
            ],
            poll_exception: Some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER),
            ..ScreenTree::new("protectedScreen", LOCK_SAFETY_INTERVAL, "device.protected-screen.observe-changes")
        }
        .topic(
            key,
            move |device_id, owner| protected_screen_changes(opening.clone(), device_id, owner),
            recoveries(&application),
            reading(&application, |application, device_id| async move {
                let owner = observer_for(Daemon, "device.protected-screen.read", "observation-protected-screen")?;
                let observation = application.get_protected_screen(&device_id, &owner).await?;
                trail_wire::protected_screen_response(&observation, CORRELATION, VERSION)
            }),
        )
    })
}

async fn protected_screen_changes(
    application: Application,
    device_id: DeviceId,
    owner: SessionOwnerRequest,
) -> TrailResult<EventStream<()>> {
    match device_id.namespace() {
        DeviceNamespace::IosDevice => application.observe_device_lock_changes(&device_id, &owner).await,
        DeviceNamespace::AndroidDevice => {
            // The credential entry coming up over the clock lock screen is no lock change (no
            // broadcast): it is a window change, which the Runner pushes. The lock signal alone still
            // serves when the Runner is down.
            let lock = application.observe_device_lock_changes(&device_id, &owner).await?;
            match application.observe_screen_content_changes(&device_id, &owner).await {
                Ok(content) => Ok(either_signal(lock, content)),
                Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
                Err(error) => {
                    LOG.debug(
                        "Protected screen follows the lock signal only; no screen change signal",
                        &[("error.type", LogValue::error(&error))],
                    );
                    Ok(lock)
                }
            }
        }
        DeviceNamespace::AndroidEmulator
        | DeviceNamespace::IosSimulator
        | DeviceNamespace::IosInstance
        | DeviceNamespace::AndroidInstance
        | DeviceNamespace::IosAppiumDevice
        | DeviceNamespace::IosAppiumSimulator
        | DeviceNamespace::AndroidAppiumDevice
        | DeviceNamespace::AndroidAppiumEmulator => {
            application.observe_screen_content_changes(&device_id, &owner).await
        }
    }
}

/// One signal out of two: either source wakes the reader; it ends when both ended or the consumer
/// left.
fn either_signal(first: EventStream<()>, second: EventStream<()>) -> EventStream<()> {
    let (sender, signals) = event_stream(Buffering::Newest(1));
    let relayed = sender.clone();
    let relay = OwnedTask::spawn(async move {
        let forward = |mut source: EventStream<()>| {
            let relayed = relayed.clone();
            async move {
                while source.next().await.is_some() {
                    relayed.send(());
                }
            }
        };
        tokio::join!(forward(first), forward(second));
        relayed.finish();
    });
    sender.on_termination(move |_| drop(relay));
    signals
}

/// `POST /v0/session-probes` (the lock state of a device whose lock holds its Session back). The
/// Android Emulator is read on the Runner's screen change signal, and every second while the Runner is
/// down, which is what a locked device looks like. A physical device is read on its own lock change
/// signal. The iOS Simulator reports no lock: its answer is a constant.
fn device_lock(application: &Application) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("deviceLock", move |key| {
        let opening = application.clone();
        device_lock_topic(
            key,
            move |device_id, owner| {
                let application = opening.clone();
                async move {
                    match device_id.namespace().environment() {
                        DeviceEnvironment::Physical => {
                            application.observe_device_lock_changes(&device_id, &owner).await
                        }
                        DeviceEnvironment::Emulator | DeviceEnvironment::Simulator | DeviceEnvironment::Instance => {
                            application.observe_screen_content_changes(&device_id, &owner).await
                        }
                    }
                }
            },
            recoveries(&application),
            reading(&application, |application, device_id| async move {
                let owner = observer_for(Daemon, "session.probe", "observation-device-lock")?;
                let probe = application.probe_session(&device_id, &owner).await?;
                Ok(trail_wire::probe(&probe, CORRELATION, VERSION))
            }),
        )
    })
}

fn device_lock_topic<Opening>(
    key: &ObservationKey,
    signals: impl Fn(DeviceId, SessionOwnerRequest) -> Opening + Send + Sync + 'static,
    recoveries: OpenRecoveries,
    read: ReadDevice<api::SessionProbeResponse>,
) -> TrailResult<SignaledDeviceTopic<api::SessionProbeResponse>>
where
    Opening: Future<Output = TrailResult<EventStream<()>>> + Send + 'static,
{
    let physical = key.device_id.as_ref().is_some_and(|id| id.namespace().environment() == DeviceEnvironment::Physical);
    // One memory per shared observation (per device): never shared between devices.
    let memory = Arc::new(DeviceLockMemory::default());
    ScreenTree {
        signaled_safety_interval: if physical { LOCK_SAFETY_INTERVAL } else { SCREEN_TREE_SAFETY_INTERVAL },
        // Only the Emulator's lock takes the Runner (the signal's source) down.
        unsignaled_interval: (!physical).then_some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER.interval),
        signaled_on: &[DeviceNamespace::AndroidEmulator, DeviceNamespace::IosDevice, DeviceNamespace::AndroidDevice],
        constant_on: &[DeviceNamespace::IosSimulator, DeviceNamespace::IosInstance, DeviceNamespace::AndroidInstance],
        poll_exception: Some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER),
        ..ScreenTree::new("deviceLock", LOCK_SAFETY_INTERVAL, "session.probe.observe-changes")
    }
    .topic(
        key,
        signals,
        recoveries,
        Arc::new(move |device_id, key| {
            let (reading, memory) = (read(device_id, key), memory.clone());
            Box::pin(async move { Ok(memory.settle(reading.await?)) })
        }),
    )
}

/// `POST /v0/biometrics/prompt`, read when the screen may have changed (the sheet is drawn): the
/// Runner's push on the Android Emulator (every second while the Runner is down), framebuffer redraws
/// on the iOS Simulator, input and shared video frames for app instances.
fn biometric_prompt(application: &Application) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("biometricPrompt", move |key| {
        ScreenTree {
            unsignaled_interval: Some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER.interval),
            signaled_read_spacing: PROMPT_READ_SPACING,
            poll_exception: Some(ObservationPollExceptions::ANDROID_LOCKED_RUNNER),
            ..ScreenTree::new("biometricPrompt", PROMPT_READ_SPACING, "tools.biometrics.detect-prompt.observe-changes")
        }
        .on_screen_changes(&application, key, |application, device_id| async move {
            let owner = observer_for(Daemon, "tools.biometrics.detect-prompt", "observation-biometric-prompt")?;
            let result = application.detect_biometric_prompt(&device_id, &owner).await?;
            trail_wire::biometric_prompt(&result, CORRELATION, VERSION)
        })
    })
}

/// The parameters the tree topics read from the observation key.
mod parameters {
    use super::*;

    const DEFAULT_INTERVAL: i64 = 250;
    const LONGEST_INTERVAL: i64 = 2_000;

    pub(super) fn interval(key: &ObservationKey) -> TrailResult<Duration> {
        let milliseconds = match key.parameters.get("intervalMs") {
            None => DEFAULT_INTERVAL,
            Some(raw) => raw.parse::<i64>().map_err(|_| {
                invalid("intervalMs", "The observation interval must be a whole number of milliseconds.")
            })?,
        };
        Ok(Duration::from_millis(milliseconds.clamp(DEFAULT_INTERVAL, LONGEST_INTERVAL).unsigned_abs()))
    }

    pub(super) fn detail(key: &ObservationKey) -> TrailResult<AccessibilityTreeDetail> {
        let Some(raw) = key.parameters.get("detail") else { return Ok(AccessibilityTreeDetail::Standard) };
        AccessibilityTreeDetail::from_raw(raw).ok_or_else(|| invalid("detail", "Unknown accessibility tree detail."))
    }

    /// Clients send the layers in declaration order so equal sets share one observation key; any
    /// order is accepted here.
    pub(super) fn layers(key: &ObservationKey) -> TrailResult<HashSet<AccessibilityTreeLayer>> {
        let raw = key.parameters.get("include").map_or("", String::as_str);
        if raw.is_empty() {
            return Ok(HashSet::new());
        }
        raw.split(',')
            .map(|name| {
                AccessibilityTreeLayer::from_raw(name)
                    .ok_or_else(|| invalid("include", "Unknown accessibility tree layer."))
            })
            .collect()
    }

    /// An unknown parameter would only split the shared observation; it is refused instead.
    pub(super) fn reject(key: &ObservationKey, allowed: &[&str]) -> TrailResult<()> {
        match unknown_parameter(key, allowed) {
            Some(unknown) => Err(invalid(unknown, "The topic does not take this parameter.")),
            None => Ok(()),
        }
    }

    pub(super) fn invalid(parameter: &str, message: &str) -> TrailError {
        TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", format!("params.{parameter}"))
    }
}

/// The last perception value one shared observation sent.
///
/// Every snapshot gets a fresh id and capture time, so two reads of an unchanged screen never encode
/// alike. When everything else a reader sees is the same (every element and every other field,
/// compared exactly) the read answers the value already sent, and the tree does not go out again.
#[derive(Default)]
struct PerceptionMemory {
    last: Mutex<Option<api::PerceptionSnapshotResponse>>,
}

impl PerceptionMemory {
    fn settle(&self, next: api::PerceptionSnapshotResponse) -> api::PerceptionSnapshotResponse {
        let mut last = locked(&self.last);
        match &*last {
            Some(previous) if same_screen(previous, &next) => previous.clone(),
            _ => last.insert(next).clone(),
        }
    }
}

fn same_screen(a: &api::PerceptionSnapshotResponse, b: &api::PerceptionSnapshotResponse) -> bool {
    a.semantic_fingerprint == b.semantic_fingerprint
        && a.elements == b.elements
        && a.session_id == b.session_id
        && a.generation == b.generation
        && a.mutation_sequence == b.mutation_sequence
        && a.projection == b.projection
        && a.device_id == b.device_id
        && a.application_id == b.application_id
        && a.geometry == b.geometry
        && a.quality == b.quality
        && a.truncated == b.truncated
        && a.truncation_reason == b.truncation_reason
        && a.omitted_element_count == b.omitted_element_count
        && a.readiness == b.readiness
        && a.keyboard_visible == b.keyboard_visible
        && a.offscreen == b.offscreen
        && a.presence == b.presence
}

/// The last device lock value one shared observation sent.
///
/// A probe carries per-read measurements: its round trip, the response metadata, the Session's idle
/// time, and the daemon observer's own finite leases (the probe's and those of the other observation
/// reads running beside it), each with a fresh owner id and acquisition time. When everything else is
/// equal the read answers the value already sent: subscribers see a change of lock state, Session or
/// of any other client's ownership, never a new measurement of the same device.
#[derive(Default)]
struct DeviceLockMemory {
    last: Mutex<Option<api::SessionProbeResponse>>,
}

impl DeviceLockMemory {
    fn settle(&self, next: api::SessionProbeResponse) -> api::SessionProbeResponse {
        let mut last = locked(&self.last);
        match &*last {
            Some(previous)
                if previous.released == next.released
                    && previous.device_lock == next.device_lock
                    && same_session(&previous.session, &next.session) =>
            {
                previous.clone()
            }
            _ => last.insert(next).clone(),
        }
    }
}

fn same_session(a: &api::SessionSnapshot, b: &api::SessionSnapshot) -> bool {
    let (observers_of_a, observers_of_b) = (observer_owners(a), observer_owners(b));
    let owners_of_others = |session: &api::SessionSnapshot, observers: &HashSet<String>| -> Vec<api::SessionOwner> {
        session.owners.iter().filter(|owner| !observers.contains(&owner.owner_id)).cloned().collect()
    };
    let claims_of_others = |session: &api::SessionSnapshot, observers: &HashSet<String>| -> Vec<api::SessionClaim> {
        session.claims.iter().filter(|claim| !observers.contains(&claim.owner_id)).cloned().collect()
    };
    // Each observer lease adds one reference; the rest is everybody else's.
    let references_of_others =
        |session: &api::SessionSnapshot, observers: &HashSet<String>| session.refcount - observers.len() as i64;
    a.device_id == b.device_id
        && a.session_id == b.session_id
        && a.daemon_boot_id == b.daemon_boot_id
        && a.generation == b.generation
        && a.boot_identity == b.boot_identity
        && a.state == b.state
        && a.readiness == b.readiness
        && a.health == b.health
        && a.created_monotonic_nanoseconds == b.created_monotonic_nanoseconds
        && a.last_failure == b.last_failure
        && a.stale_release_count == b.stale_release_count
        && owners_of_others(a, &observers_of_a) == owners_of_others(b, &observers_of_b)
        && claims_of_others(a, &observers_of_a) == claims_of_others(b, &observers_of_b)
        && references_of_others(a, &observers_of_a) == references_of_others(b, &observers_of_b)
}

/// The daemon observer's own leases: finite, one per read, never somebody else's ownership.
fn observer_owners(session: &api::SessionSnapshot) -> HashSet<String> {
    session
        .owners
        .iter()
        .filter(|owner| owner.client_instance_id == OBSERVER_CLIENT_INSTANCE_ID)
        .map(|owner| owner.owner_id.clone())
        .collect()
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use serde_json::{Value, json};
    use trail_base::EventSender;

    use super::*;
    use crate::observations::ObservationEmitter;

    fn owner(id: &str, instance: &str, acquired: i64) -> api::SessionOwner {
        api::SessionOwner {
            owner_id: id.to_owned(),
            client_kind: if instance == OBSERVER_CLIENT_INSTANCE_ID {
                api::ClientKind::Unknown
            } else {
                api::ClientKind::Desktop
            },
            client_instance_id: instance.to_owned(),
            operation: "session.probe".to_owned(),
            correlation_id: "observation-device-lock".to_owned(),
            acquired_monotonic_nanoseconds: acquired,
            client_name: None,
        }
    }

    fn probe(
        lock: api::DeviceLockState,
        round_trip_milliseconds: f64,
        idle_since: Option<i64>,
        owners: Vec<api::SessionOwner>,
    ) -> api::SessionProbeResponse {
        api::SessionProbeResponse {
            session: api::SessionSnapshot {
                device_id: "ios-device:00008150-0001".to_owned(),
                session_id: "session-1".to_owned(),
                daemon_boot_id: "boot".to_owned(),
                generation: 1,
                boot_identity: None,
                state: api::SessionState::Ready,
                readiness: api::SessionReadiness::Ready,
                refcount: owners.len() as i64,
                owners,
                claims: Vec::new(),
                health: api::SessionHealth::Healthy,
                created_monotonic_nanoseconds: 1,
                idle_since_monotonic_nanoseconds: idle_since,
                last_failure: None,
                stale_release_count: 0,
            },
            released: true,
            round_trip_milliseconds,
            device_lock: Some(lock),
            metadata: api::ResponseMetadata {
                protocol_version: api::ProtocolVersion { major: 0, minor: 1 },
                correlation_id: CORRELATION.to_owned(),
            },
        }
    }

    #[test]
    fn a_probe_that_differs_only_in_measurements_answers_the_value_already_sent() {
        let memory = DeviceLockMemory::default();
        let observer = |id: &str, acquired| owner(id, OBSERVER_CLIENT_INSTANCE_ID, acquired);
        let first = probe(api::DeviceLockState::Unlocked, 3.2, None, vec![observer("o-1", 10)]);
        let second = probe(api::DeviceLockState::Unlocked, 7.9, Some(99), vec![observer("o-2", 20)]);
        assert_eq!(memory.settle(first.clone()), first);
        assert_eq!(memory.settle(second), first);
    }

    #[test]
    fn a_lock_change_or_another_clients_ownership_is_a_new_value() {
        let memory = DeviceLockMemory::default();
        let observer = |id: &str, acquired| owner(id, OBSERVER_CLIENT_INSTANCE_ID, acquired);
        memory.settle(probe(api::DeviceLockState::Unlocked, 3.0, None, vec![observer("o-1", 10)]));

        let locked = probe(api::DeviceLockState::Locked, 4.0, None, vec![observer("o-2", 20)]);
        assert_eq!(memory.settle(locked.clone()), locked);

        let owners = vec![observer("o-3", 30), owner("desktop-1", "desktop", 25)];
        let shared = probe(api::DeviceLockState::Locked, 5.0, None, owners);
        assert_eq!(memory.settle(shared.clone()), shared);
    }

    fn lock_of(body: Option<Vec<u8>>) -> Value {
        let reading: Value = serde_json::from_slice(&body.expect("a reading")).unwrap();
        assert_eq!(reading["state"], json!("available"));
        reading["data"]["deviceLock"].clone()
    }

    #[tokio::test(start_paused = true)]
    async fn a_physical_device_is_read_on_its_lock_change_signal_not_on_the_safety_interval() {
        let lock = Arc::new(Mutex::new(api::DeviceLockState::Locked));
        let opened = Arc::new(Mutex::new(Vec::<(DeviceId, EventSender<()>)>::new()));
        let device_id = DeviceId::new(DeviceNamespace::IosDevice, "00008150-0001").unwrap();
        let key = ObservationKey::new("deviceLock", Some(device_id.clone()), Default::default());
        let (signals, read) = (opened.clone(), lock.clone());
        let topic = device_lock_topic(
            &key,
            move |device_id, owner| {
                assert_eq!(owner.operation, "session.probe.observe-changes");
                let (sender, stream) = event_stream(Buffering::Unbounded);
                locked(&signals).push((device_id, sender));
                async move { Ok(stream) }
            },
            Arc::new(|| merged_signals(Vec::new())),
            Arc::new(move |_, _| {
                let reading = probe(*locked(&read), 1.0, None, Vec::new());
                Box::pin(async move { Ok(reading) })
            }),
        )
        .unwrap();
        assert_eq!(topic.safety_interval, Some(Duration::from_secs(30)));
        assert_eq!(topic.unsignaled_interval, None);

        let feed = topic.feed(&key).unwrap();
        let (sender, mut bodies) = event_stream(Buffering::Unbounded);
        let _running = OwnedTask::spawn(async move {
            let emitter = ObservationEmitter::new(move |body| {
                sender.send(body);
                Box::pin(async {})
            });
            feed.run(emitter).await.unwrap();
        });
        assert_eq!(lock_of(bodies.next().await), json!("locked"));

        // The user unlocked the device: only the signal can wake the read before the safety net.
        let asked = tokio::time::Instant::now();
        *locked(&lock) = api::DeviceLockState::Unlocked;
        let (observed, signal) = locked(&opened).pop().expect("the lock signal is open");
        assert_eq!(observed, device_id);
        signal.send(());
        assert_eq!(lock_of(bodies.next().await), json!("unlocked"));
        assert!(asked.elapsed() < Duration::from_secs(30));
    }

    #[tokio::test]
    async fn either_signal_wakes_the_reader_and_it_ends_with_the_last_of_them() {
        let (lock, lock_signals) = event_stream(Buffering::Unbounded);
        let (content, content_signals) = event_stream(Buffering::Unbounded);
        let mut signals = either_signal(lock_signals, content_signals);
        lock.send(());
        assert_eq!(signals.next().await, Some(()));
        lock.finish();
        content.send(());
        assert_eq!(signals.next().await, Some(()));
        content.finish();
        assert_eq!(signals.next().await, None);
    }
}
