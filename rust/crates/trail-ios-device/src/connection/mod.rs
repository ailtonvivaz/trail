//! The Session connection of a physical iPhone for one generation: the tunnel is the substrate,
//! `ping` is a round trip over it, and the lock state comes from the generation's monitor, pushed
//! to the `deviceLock` topic through `device_lock_changes()`. Trail never unlocks the device.
//!
//! The screen mirror is the HEVC display stream of the same tunnel: one device stream per
//! connection, opened with the first subscriber and stopped on the device when the last one leaves
//! (a media session also holds the iPhone microphone). `shutdown()` stops it, confirmed, before
//! the tunnel closes. A screenshot always goes through the device's screen-capture service, which
//! starts no media session. Touch input is the universal HID service of the same tunnel.
//!
//! The generation is bound to one transport. Losing that transport is not this connection's
//! business: the adapter's live power state answers from presence and the Runtime's power watch
//! ends the Session.

mod accessibility_tree;
mod applications;
mod capabilities;
mod element_access;
mod element_input;
mod geometry;
mod going_home;
mod input;
mod input_senders;
mod orientation;
mod perception;
mod signals;
mod state_tools;
#[cfg(test)]
mod ui_grid_tests;
mod video;

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use trail_base::{
    ContinuousRuntimeClock, DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult, capability_of,
};
use trail_device::{DeviceLockState, DeviceTransport, PhysicalDeviceDiagnostic};
use trail_ios_device_accessibility::{
    IosDeviceApplicationProcessLookup, IosDeviceRemoteAxSession, IosDeviceVoiceOverObservation,
    IosDeviceVoiceOverSpeech,
};
use trail_ios_device_applications::{
    IosDeviceApplicationContextProvider, IosDeviceApplicationContextProviderOptions, IosDeviceApplicationMapper,
    IosDeviceApplicationProvider, IosDeviceApplicationProviderOptions,
};
use trail_ios_device_contracts::{
    IosDeviceActivitySignal, IosDeviceApplicationPolicy, IosDeviceExpectedExits, IosDeviceGeneration,
    IosDeviceGenerationAttachments, IosDeviceGenerationInfo, IosDeviceHostInstalling, IosDevicePanelPoint,
    IosDeviceProcessStartSignal, IosDeviceRemoteAxOpening, IosDeviceScreenEdge, IosDeviceServices,
    IosDeviceSessionBinding, IosDeviceSharedReads, IosDeviceSlowLinkTracker, IosDeviceTouchContact,
};
use trail_ios_device_stream::IosDeviceScreenStreamHub;
use trail_ios_frame::IosDeviceFrameResolving;
use trail_ios_shared::IosSignalBroadcast;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{DigitizerContactIdentifiers, SessionTeardownReport};
use trail_screen_recording::{ScreenVideoSoundFiles, UnavailableScreenVideoSoundFiles};

use crate::orientation_watch::IosDeviceOrientationWatch;
use going_home::IosDeviceHomePress;

pub use accessibility_tree::IosDeviceAccessibilityTreeMapper;
pub use geometry::IosDeviceInterfaceTurn;
pub use signals::{IosDeviceApplicationInventorySignals, IosDeviceChannelSignal, IosDeviceSettingsSignals};
pub use state_tools::IosDeviceStateRestorer;

pub(crate) static LOG: Logger = Logger::new(Area::Ios, "device-session");

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // What these guard is replaced whole, never left half written.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

/// What a Session is made of. [`IosDeviceSessionParts::new`] fills the defaults; the adapter and
/// the tests replace what they have.
pub struct IosDeviceSessionParts {
    pub device_id: DeviceId,
    pub udid: String,
    pub generation: Arc<dyn IosDeviceGeneration>,
    pub lock_signals: Arc<IosSignalBroadcast>,
    pub screen_stream: Arc<IosDeviceScreenStreamHub>,
    pub clock: SharedClock,
    pub on_shutdown: Box<dyn FnOnce() + Send>,
    /// The device's DeviceKit frame; `None` when its hardware model is unknown.
    pub device_frame_resolver: Option<Arc<dyn IosDeviceFrameResolving>>,
    /// `None`: the Session's own answers, failing closed until bound.
    pub application_policy: Option<IosDeviceApplicationPolicy>,
    pub slow_link: Option<Arc<IosDeviceSlowLinkTracker>>,
    /// The request and probe timeouts of the remote accessibility service.
    pub remote_ax_timeouts: Option<(Duration, Duration)>,
    /// Whether `devicecontrol` can turn the device by command (iOS 27 and later).
    pub supports_command_rotation: bool,
    /// Whether VoiceOver reads touches from the host (iOS 27 and later).
    pub voice_over_reads_host_touch: bool,
    pub host_installer: Option<Arc<dyn IosDeviceHostInstalling>>,
    /// Makes the sound file of a video asked to have sound.
    pub sounds: Arc<dyn ScreenVideoSoundFiles>,
}

impl IosDeviceSessionParts {
    pub fn new(
        device_id: DeviceId,
        udid: impl Into<String>,
        generation: Arc<dyn IosDeviceGeneration>,
        lock_signals: Arc<IosSignalBroadcast>,
        screen_stream: Arc<IosDeviceScreenStreamHub>,
    ) -> Self {
        Self {
            device_id,
            udid: udid.into(),
            generation,
            lock_signals,
            screen_stream,
            clock: ContinuousRuntimeClock::shared(),
            on_shutdown: Box::new(|| {}),
            device_frame_resolver: None,
            application_policy: None,
            slow_link: None,
            remote_ax_timeouts: None,
            supports_command_rotation: true,
            voice_over_reads_host_touch: true,
            host_installer: None,
            sounds: Arc::new(UnavailableScreenVideoSoundFiles),
        }
    }
}

/// The mirror's live contact and the screen edge it began on.
#[derive(Clone)]
struct PointerContact {
    gesture_id: String,
    edge: IosDeviceScreenEdge,
    point: IosDevicePanelPoint,
}

type Teardown = Shared<BoxFuture<'static, SessionTeardownReport>>;

pub struct IosDeviceSessionConnection {
    this: Weak<Self>,
    device_id: DeviceId,
    udid: String,
    info: IosDeviceGenerationInfo,
    generation: Arc<dyn IosDeviceGeneration>,
    clock: SharedClock,
    lock_signals: Arc<IosSignalBroadcast>,
    screen_stream: Arc<IosDeviceScreenStreamHub>,
    on_shutdown: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    device_frame_resolver: Option<Arc<dyn IosDeviceFrameResolving>>,
    /// `None` when the generation offers no device tools, which answers `capability_unavailable`.
    applications: Option<Arc<IosDeviceApplicationProvider>>,
    application_context: Option<Arc<IosDeviceApplicationContextProvider>>,
    /// `None` when the generation cannot open the service.
    remote_ax: Option<Arc<IosDeviceRemoteAxSession>>,
    /// Which process runs an application; the remote accessibility service reads by pid.
    process_lookup: Option<Arc<IosDeviceApplicationProcessLookup>>,
    /// The Session's view of this generation, bound by the Runtime right after creation.
    session_binding: IosDeviceSessionBinding,
    expected_exits: Arc<IosDeviceExpectedExits>,
    /// Fired after each launch, activation, URL or input action Trail performs.
    activity: Arc<IosDeviceActivitySignal>,
    /// Fired after each launch, activation or URL: the crash watch's cue. Input does not fire it.
    process_starts: Arc<IosDeviceProcessStartSignal>,
    /// The device tools with the large tables read once for every consumer at a time.
    shared_reads: Option<Arc<IosDeviceSharedReads>>,
    /// What the tool providers keep for this generation: it ends with the connection.
    attachments: Arc<IosDeviceGenerationAttachments>,
    orientation_watch: IosDeviceOrientationWatch,
    supports_command_rotation: bool,
    voice_over_reads_host_touch: bool,
    sounds: Arc<dyn ScreenVideoSoundFiles>,
    /// The one teardown of this generation; later callers wait for it before reporting absence.
    teardown: Mutex<Option<Teardown>>,
    pointer_contact: Mutex<Option<PointerContact>>,
    /// The live multi-finger gesture and the contacts last sent, so teardown lifts every finger.
    multi_finger_contact: Mutex<Option<(String, Vec<IosDeviceTouchContact>)>>,
    contact_identifiers: Mutex<DigitizerContactIdentifiers>,
    home_press: IosDeviceHomePress,
    /// Whether the interface draws sideways, as last read: the screen geometry turns with it, and
    /// point input converts by it.
    interface_turn: Mutex<Option<IosDeviceInterfaceTurn>>,
    /// Whether a VoiceOver gesture has a finger down: its first frame re-reads `interface_turn`.
    voice_over_gesture_down: Mutex<bool>,
    /// The interface's point grid as the last tree read found it.
    ui_grid: Mutex<Option<geometry::IosDeviceUiGrid>>,
    tree_outline: Mutex<perception::IosDeviceTreeOutline>,
}

impl IosDeviceSessionConnection {
    pub fn new(parts: IosDeviceSessionParts) -> Arc<Self> {
        let IosDeviceSessionParts {
            device_id,
            udid,
            generation,
            lock_signals,
            screen_stream,
            clock,
            on_shutdown,
            device_frame_resolver,
            application_policy,
            slow_link,
            remote_ax_timeouts,
            supports_command_rotation,
            voice_over_reads_host_touch,
            host_installer,
            sounds,
        } = parts;
        let session_binding = IosDeviceSessionBinding::new();
        let expected_exits = Arc::new(IosDeviceExpectedExits::default());
        let policy = application_policy.unwrap_or_else(|| session_binding.policy(expected_exits.clone()));
        let alive = {
            let generation = generation.clone();
            Arc::new(move || generation.is_alive()) as Arc<dyn Fn() -> bool + Send + Sync>
        };
        let shared_reads = capability_of::<dyn IosDeviceServices, _>(&generation)
            .map(|base| Arc::new(IosDeviceSharedReads::new(base, udid.clone())));
        let services = shared_reads.clone().map(|reads| reads as Arc<dyn IosDeviceServices>);
        let applications = services.clone().map(|services| {
            Arc::new(IosDeviceApplicationProvider::new(
                services,
                device_id.clone(),
                udid.clone(),
                IosDeviceApplicationProviderOptions {
                    policy,
                    slow_link,
                    generation_alive: alive.clone(),
                    host_installer,
                    ..IosDeviceApplicationProviderOptions::default()
                },
            ))
        });
        let activity = Arc::new(IosDeviceActivitySignal::new());
        let application_context = services.clone().map(|services| {
            let (activity, lock_signals) = (activity.clone(), lock_signals.clone());
            Arc::new(IosDeviceApplicationContextProvider::new(
                services,
                device_id.clone(),
                udid.clone(),
                IosDeviceApplicationContextProviderOptions {
                    clock: clock.clone(),
                    generation_alive: alive.clone(),
                    wake_ups: Arc::new(move || vec![activity.subscribe(), lock_signals.subscribe()]),
                    ..IosDeviceApplicationContextProviderOptions::default()
                },
            ))
        });
        let remote_ax = capability_of::<dyn IosDeviceRemoteAxOpening, _>(&generation).map(|opener| {
            let (request, probe) = remote_ax_timeouts.unwrap_or((
                IosDeviceRemoteAxSession::DEFAULT_REQUEST_TIMEOUT,
                IosDeviceRemoteAxSession::DEFAULT_PROBE_TIMEOUT,
            ));
            Arc::new(IosDeviceRemoteAxSession::new(opener, device_id.clone(), alive.clone(), request, probe))
        });
        let process_lookup = services.map(|services| {
            Arc::new(IosDeviceApplicationProcessLookup::new(
                services,
                Arc::new(|executable: Option<&str>, bundle_path: &str| {
                    IosDeviceApplicationMapper::is_process(executable, bundle_path)
                }),
            ))
        });
        let orientation_watch = {
            let generation = generation.clone();
            IosDeviceOrientationWatch::new(
                udid.clone(),
                clock.clone(),
                Arc::new(move || {
                    let generation = generation.clone();
                    async move {
                        generation.orientation(trail_ios_device_contracts::IosDeviceOrientationRequest::Read).await
                    }
                    .boxed()
                }),
            )
        };
        Arc::new_cyclic(|this| Self {
            this: this.clone(),
            device_id,
            udid,
            info: generation.info().clone(),
            generation,
            clock,
            lock_signals,
            screen_stream,
            on_shutdown: Mutex::new(Some(on_shutdown)),
            device_frame_resolver,
            applications,
            application_context,
            remote_ax,
            process_lookup,
            session_binding,
            expected_exits,
            activity,
            process_starts: Arc::new(IosDeviceProcessStartSignal::new()),
            shared_reads,
            attachments: Arc::new(IosDeviceGenerationAttachments::new()),
            orientation_watch,
            supports_command_rotation,
            voice_over_reads_host_touch,
            sounds,
            teardown: Mutex::default(),
            pointer_contact: Mutex::default(),
            multi_finger_contact: Mutex::default(),
            contact_identifiers: Mutex::default(),
            home_press: IosDeviceHomePress::default(),
            interface_turn: Mutex::default(),
            voice_over_gesture_down: Mutex::default(),
            ui_grid: Mutex::default(),
            tree_outline: Mutex::default(),
        })
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.device_id
    }

    pub fn udid(&self) -> &str {
        &self.udid
    }

    pub fn info(&self) -> &IosDeviceGenerationInfo {
        &self.info
    }

    pub fn transport(&self) -> DeviceTransport {
        self.info.transport
    }

    /// Exits this connection asked for, read by the crash watcher.
    pub fn expected_exits(&self) -> &Arc<IosDeviceExpectedExits> {
        &self.expected_exits
    }

    pub fn process_starts(&self) -> &Arc<IosDeviceProcessStartSignal> {
        &self.process_starts
    }

    pub fn voice_over_reads_host_touch(&self) -> bool {
        self.voice_over_reads_host_touch
    }

    fn not_ready(&self, message: &str, reason: &str) -> TrailError {
        TrailError::new(TrailErrorCode::DeviceNotReady, message)
            .retryable(true)
            .detail("deviceId", self.device_id.as_str())
            .detail("reason", reason)
    }

    fn require_open(&self) -> TrailResult<()> {
        if locked(&self.teardown).is_some() {
            return Err(self.not_ready("The physical device session is closed.", "session_closed"));
        }
        Ok(())
    }

    async fn ping_tunnel(&self) -> TrailResult<()> {
        self.require_open()?;
        self.generation.ping().await.map_err(|error| {
            LOG.debug(
                "physical device tunnel round trip failed",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("transport", LogValue::public(self.info.transport.as_str())),
                    ("error.type", LogValue::error_type(&error)),
                    ("error", LogValue::error(&error)),
                ],
            );
            self.not_ready(
                "The connection to the physical device was lost.",
                PhysicalDeviceDiagnostic::DeviceDisconnected.as_str(),
            )
        })
    }

    fn lock_state(&self) -> DeviceLockState {
        // Unknown (the lock read failed; the generation retries it shortly) never passes for
        // unlocked: lock-gated capabilities answer "still preparing" and the caller retries.
        self.generation.lock_state().unwrap_or(DeviceLockState::Unlocking)
    }

    /// Ends the Session once; every caller gets the same report. The teardown runs in a task of
    /// its own, so a caller that gives up does not leave it halfway.
    async fn shut_down(&self) -> SessionTeardownReport {
        let report = {
            let mut teardown = locked(&self.teardown);
            match &*teardown {
                Some(report) => report.clone(),
                None => {
                    let Some(connection) = self.this.upgrade() else {
                        // Unreachable: a caller holds the connection it calls.
                        return SessionTeardownReport::new(false, Vec::new());
                    };
                    let task = tokio::spawn(async move { connection.tear_down().await });
                    let report = async move {
                        task.await.unwrap_or_else(|error| {
                            LOG.notice(
                                "The physical device Session teardown did not finish",
                                &[("cause", LogValue::error(&error))],
                            );
                            SessionTeardownReport::new(false, Vec::new())
                        })
                    }
                    .boxed()
                    .shared();
                    *teardown = Some(report.clone());
                    report
                }
            }
        };
        report.await
    }

    async fn tear_down(&self) -> SessionTeardownReport {
        // The device's media session first: stopping it needs the tunnel.
        let mirror = self.screen_stream.shutdown().await;
        self.orientation_watch.finish();
        // The accessibility connection says goodbye while the tunnel is still up.
        if let Some(remote_ax) = &self.remote_ax {
            remote_ax.shutdown().await;
        }
        self.lift_live_multi_finger_contacts().await;
        if let Some(observation) = self.attachments.existing::<IosDeviceVoiceOverObservation>() {
            observation.close().await;
        }
        if let Some(speech) = self.attachments.existing::<IosDeviceVoiceOverSpeech>() {
            speech.close().await;
        }
        self.generation.close().await;
        self.lock_signals.finish();
        self.activity.finish();
        self.process_starts.finish();
        if let Some(reads) = &self.shared_reads {
            reads.finish();
        }
        let on_shutdown = locked(&self.on_shutdown).take();
        if let Some(on_shutdown) = on_shutdown {
            on_shutdown();
        }
        // The tunnel closes with the generation; what can stay on the device is a media session
        // whose stop was not confirmed (it dies by its timeout, and the next open stops it).
        mirror
    }
}
