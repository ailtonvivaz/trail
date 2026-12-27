//! Owns one warm Android producer and isolates each consumer behind a bounded mailbox.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use tokio::sync::oneshot;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use trail_runtime::{
    PlatformVisualObservationSubscription, PlatformVisualSample, ScreenGeometry, ScreenStreamEpoch,
    SessionTeardownReport,
};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamLimits, ScreenStreamProducerStatistics, ScreenStreamStatistics,
    ScreenStreamTerminal,
};

use super::android_bounded_screen_stream_mailbox::AndroidBoundedScreenStreamMailbox;
use super::android_screen_stream_source::{
    AndroidGeometryResolver, AndroidScreenStreamPacket, AndroidScreenStreamSourceEvent, AndroidScreenStreamSourcing,
    AndroidScreenStreamVisualFrame, AndroidStreamControlTarget,
};
use trail_android::log::STREAM;

#[async_trait]
pub trait AndroidScreenStreamHubbing: Send + Sync {
    fn open_screen_stream(&self, geometry: ScreenGeometry) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>>;

    fn open_screen_stream_with_limits(
        &self,
        geometry: ScreenGeometry,
        _maximum_chunks: usize,
        _maximum_bytes: usize,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.open_screen_stream(geometry)
    }

    fn open_visual_observation(
        &self,
        geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>>;

    async fn shutdown(&self) -> SessionTeardownReport;

    /// `guest_serial` is the adb serial the guest commands ride when the generation's own route is
    /// gone but the same boot is reachable over another one.
    async fn recover_absence(&self, guest_serial: Option<String>) -> SessionTeardownReport;

    /// The producer's control channel, starting the producer when no subscriber started it yet;
    /// `declared_geometry` is read only then.
    async fn control_target(
        &self,
        _declared_geometry: AndroidGeometryResolver,
    ) -> TrailResult<AndroidStreamControlTarget> {
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "This Android screen stream has no control channel.",
        )
        .detail("capability", "streamControl"))
    }
}

type Teardown = Shared<BoxFuture<'static, SessionTeardownReport>>;
type VisualDelivery = TrailResult<PlatformVisualSample>;

struct VisualOwner {
    minimum_sequence: u64,
    /// The sample asked for when the observation opened is still for its first `latest`.
    asked_at_open: bool,
    waiter: Option<oneshot::Sender<VisualDelivery>>,
}

#[derive(Clone)]
struct CachedDecoderConfiguration {
    epoch: ScreenStreamEpoch,
    format: ScreenStreamFormat,
    geometry: ScreenGeometry,
    payload: Bytes,
}

type Mailboxes = Vec<Arc<AndroidBoundedScreenStreamMailbox>>;

enum EncodedPacketAdmission {
    Configuration(Mailboxes),
    SynchronizationPoint {
        epoch: ScreenStreamEpoch,
        configuration: CachedDecoderConfiguration,
        configuration_sequence: u64,
        keyframe_sequence: u64,
        mailboxes: Mailboxes,
    },
    Delta {
        epoch: ScreenStreamEpoch,
        sequence: u64,
        mailboxes: Mailboxes,
        geometry_changed: bool,
    },
    Failure(TrailError),
}

#[derive(Default)]
struct State {
    stopped: bool,
    terminal_error: Option<TrailError>,
    source_started: bool,
    declared_geometry: Option<ScreenGeometry>,
    current_geometry: Option<ScreenGeometry>,
    epoch_raw_value: u64,
    encoded_sequence: u64,
    visual_sequence: u64,
    latest_configuration: Option<CachedDecoderConfiguration>,
    latest_visual_sample: Option<PlatformVisualSample>,
    keyframe_request_outstanding: bool,
    video_mailboxes: HashMap<u64, Arc<AndroidBoundedScreenStreamMailbox>>,
    visual_owners: HashMap<u64, VisualOwner>,
    shutdown_task: Option<Teardown>,
    recovery_flight: Option<(u64, Teardown)>,
    proven_recovery_report: Option<SessionTeardownReport>,
}

impl State {
    fn require_open(&self) -> TrailResult<()> {
        if !self.stopped {
            return Ok(());
        }
        Err(self
            .terminal_error
            .clone()
            .unwrap_or_else(|| TrailError::new(TrailErrorCode::Cancelled, "The Android screen stream hub is closed.")))
    }

    fn mailboxes(&self) -> Mailboxes {
        self.video_mailboxes.values().cloned().collect()
    }

    fn accept_geometry(&mut self, geometry: &ScreenGeometry) -> bool {
        if self.current_geometry.as_ref() == Some(geometry) {
            return false;
        }
        self.current_geometry = Some(*geometry);
        self.epoch_raw_value = if self.epoch_raw_value == u64::MAX { 1 } else { self.epoch_raw_value + 1 };
        self.latest_configuration = None;
        true
    }
}

pub struct AndroidScreenStreamHub {
    source: Arc<dyn AndroidScreenStreamSourcing>,
    clock: SharedClock,
    state: Mutex<State>,
    identifiers: AtomicU64,
    weak: Weak<AndroidScreenStreamHub>,
}

impl AndroidScreenStreamHub {
    pub fn new(source: Arc<dyn AndroidScreenStreamSourcing>, clock: SharedClock) -> Arc<Self> {
        Arc::new_cyclic(|weak| Self {
            source,
            clock,
            state: Mutex::new(State::default()),
            identifiers: AtomicU64::new(1),
            weak: weak.clone(),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn next_identifier(&self) -> u64 {
        self.identifiers.fetch_add(1, Ordering::Relaxed)
    }

    fn ensure_source_started(&self) -> TrailResult<()> {
        let geometry = {
            let mut state = self.lock();
            state.require_open()?;
            if state.source_started {
                return Ok(());
            }
            let Some(geometry) = state.declared_geometry else {
                return Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "Android screen stream source start requires declared Runner geometry.",
                ));
            };
            // Admission is reserved before start so a reentrant source callback cannot start twice.
            state.source_started = true;
            geometry
        };

        let events = self.weak.clone();
        let terminals = self.weak.clone();
        let started = self
            .source
            .start(
                geometry,
                Arc::new(move |event| {
                    if let Some(hub) = events.upgrade() {
                        hub.receive(event);
                    }
                }),
                Arc::new(move |error| {
                    if let Some(hub) = terminals.upgrade() {
                        hub.shut_down_in_background(Some(error));
                    }
                }),
            )
            .and_then(|()| self.lock().require_open());
        if let Err(error) = &started {
            self.shut_down_in_background(Some(error.clone()));
        }
        started
    }

    fn receive(&self, event: AndroidScreenStreamSourceEvent) {
        match event {
            AndroidScreenStreamSourceEvent::Packet(packet) => self.receive_packet(packet),
            AndroidScreenStreamSourceEvent::Visual(frame) => self.receive_visual(frame),
            AndroidScreenStreamSourceEvent::Statistics(producer) => self.receive_statistics(*producer),
        }
    }

    fn receive_packet(&self, packet: AndroidScreenStreamPacket) {
        let traced = packet.kind != ScreenStreamChunkKind::Delta;
        let trace = |message| {
            if traced {
                STREAM.debug(message, &[("kind", LogValue::public(packet.kind.as_str()))]);
            }
        };
        trace("hub receive begin");
        self.admit_packet(&packet);
        trace("hub receive end");
    }

    fn admit_packet(&self, packet: &AndroidScreenStreamPacket) {
        let admission = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            Self::admission(&mut state, packet)
        };
        match admission {
            EncodedPacketAdmission::Configuration(mailboxes) => {
                for mailbox in mailboxes {
                    mailbox.await_next_synchronization_point();
                }
            }
            EncodedPacketAdmission::SynchronizationPoint {
                epoch,
                configuration,
                configuration_sequence,
                keyframe_sequence,
                mailboxes,
            } => {
                let chunk = |kind, format, sequence, payload| {
                    EncodedScreenChunk::new(
                        kind,
                        ScreenStreamCodec::H264,
                        format,
                        epoch,
                        sequence,
                        packet.captured_at_monotonic_nanoseconds,
                        packet.geometry,
                        payload,
                    )
                };
                let pair = chunk(
                    ScreenStreamChunkKind::Configuration,
                    configuration.format,
                    configuration_sequence,
                    configuration.payload,
                )
                .and_then(|configuration| {
                    chunk(ScreenStreamChunkKind::Keyframe, packet.format, keyframe_sequence, packet.payload.clone())
                        .map(|keyframe| (configuration, keyframe))
                });
                match pair {
                    Ok((configuration, keyframe)) => {
                        for mailbox in mailboxes {
                            mailbox.offer_synchronization_point(configuration.clone(), keyframe.clone());
                        }
                    }
                    Err(error) => {
                        self.shut_down_in_background(Some(error));
                    }
                }
            }
            EncodedPacketAdmission::Delta { epoch, sequence, mailboxes, geometry_changed } => {
                if geometry_changed {
                    for mailbox in &mailboxes {
                        mailbox.await_next_synchronization_point();
                    }
                    self.request_keyframe();
                }
                match EncodedScreenChunk::new(
                    ScreenStreamChunkKind::Delta,
                    ScreenStreamCodec::H264,
                    packet.format,
                    epoch,
                    sequence,
                    packet.captured_at_monotonic_nanoseconds,
                    packet.geometry,
                    packet.payload.clone(),
                ) {
                    Ok(chunk) => {
                        for mailbox in mailboxes {
                            mailbox.offer(ScreenStreamEvent::Chunk(chunk.clone()));
                        }
                    }
                    Err(error) => {
                        self.shut_down_in_background(Some(error));
                    }
                }
            }
            EncodedPacketAdmission::Failure(error) => {
                self.shut_down_in_background(Some(error));
            }
        }
    }

    fn admission(state: &mut State, packet: &AndroidScreenStreamPacket) -> EncodedPacketAdmission {
        let failure = |message: &str| {
            EncodedPacketAdmission::Failure(TrailError::new(TrailErrorCode::HostTransportUnavailable, message))
        };
        let geometry_changed = state.accept_geometry(&packet.geometry);
        let Ok(epoch) = ScreenStreamEpoch::new(state.epoch_raw_value) else {
            return failure("The Android screen stream exhausted its decoder epoch space.");
        };
        let mailboxes = state.mailboxes();
        match packet.kind {
            ScreenStreamChunkKind::Configuration => {
                if packet.payload.is_empty() || packet.payload.len() > ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES {
                    return failure("The Android screen stream producer emitted invalid H.264 configuration.");
                }
                state.latest_configuration = Some(CachedDecoderConfiguration {
                    epoch,
                    format: packet.format,
                    geometry: packet.geometry,
                    payload: packet.payload.clone(),
                });
                EncodedPacketAdmission::Configuration(mailboxes)
            }
            ScreenStreamChunkKind::Keyframe => {
                state.keyframe_request_outstanding = false;
                let compatible = state.latest_configuration.clone().filter(|configuration| {
                    configuration.epoch == epoch
                        && configuration.format == packet.format
                        && configuration.geometry == packet.geometry
                });
                let Some(configuration) = compatible else {
                    return failure(
                        "An Android H.264 keyframe arrived without compatible decoder configuration for its epoch.",
                    );
                };
                if state.encoded_sequence > u64::MAX - 2 {
                    return EncodedPacketAdmission::Failure(encoded_sequence_exhausted());
                }
                let configuration_sequence = state.encoded_sequence + 1;
                let keyframe_sequence = configuration_sequence + 1;
                state.encoded_sequence = keyframe_sequence;
                EncodedPacketAdmission::SynchronizationPoint {
                    epoch,
                    configuration,
                    configuration_sequence,
                    keyframe_sequence,
                    mailboxes,
                }
            }
            ScreenStreamChunkKind::Delta => {
                if state.encoded_sequence == u64::MAX {
                    return EncodedPacketAdmission::Failure(encoded_sequence_exhausted());
                }
                state.encoded_sequence += 1;
                EncodedPacketAdmission::Delta { epoch, sequence: state.encoded_sequence, mailboxes, geometry_changed }
            }
        }
    }

    fn receive_visual(&self, frame: AndroidScreenStreamVisualFrame) {
        let admission = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            let geometry_changed = state.accept_geometry(&frame.geometry);
            state.visual_sequence = state.visual_sequence.wrapping_add(1);
            match (state.visual_sequence, ScreenStreamEpoch::new(state.epoch_raw_value)) {
                (0, _) | (_, Err(_)) => return,
                (sequence, Ok(epoch)) => (epoch, sequence, state.mailboxes(), geometry_changed),
            }
        };
        let (epoch, sequence, mailboxes, geometry_changed) = admission;
        if geometry_changed {
            for mailbox in &mailboxes {
                mailbox.await_next_synchronization_point();
            }
            self.request_keyframe();
        }

        let sample = match PlatformVisualSample::new(
            epoch,
            sequence,
            frame.captured_at_monotonic_nanoseconds,
            frame.geometry,
            frame.luma,
        ) {
            Ok(sample) => sample,
            Err(error) => {
                self.shut_down_in_background(Some(error));
                return;
            }
        };

        let mut state = self.lock();
        if state.stopped {
            return;
        }
        state.latest_visual_sample = Some(sample.clone());
        for owner in state.visual_owners.values_mut() {
            if sample.sequence < owner.minimum_sequence {
                continue;
            }
            // A waiter whose caller left is not owed the sample: it stays cached for the next one.
            let Some(waiter) = owner.waiter.take().filter(|waiter| !waiter.is_closed()) else { continue };
            if waiter.send(Ok(sample.clone())).is_ok() {
                owner.minimum_sequence = sample.sequence.wrapping_add(1);
            }
        }
    }

    fn receive_statistics(&self, producer: ScreenStreamProducerStatistics) {
        let (epoch, mailboxes) = {
            let state = self.lock();
            if state.stopped {
                return;
            }
            let Ok(epoch) = ScreenStreamEpoch::new(state.epoch_raw_value) else { return };
            (epoch, state.mailboxes())
        };
        for mailbox in mailboxes {
            let statistics =
                ScreenStreamStatistics::new(self.clock.now(), epoch, producer, mailbox.statistics_snapshot());
            mailbox.offer(ScreenStreamEvent::Statistics(Box::new(statistics)));
        }
    }

    fn request_keyframe(&self) {
        let should_request = {
            let mut state = self.lock();
            if state.stopped || !state.source_started || state.keyframe_request_outstanding {
                false
            } else {
                state.keyframe_request_outstanding = true;
                true
            }
        };
        if should_request {
            self.source.request_keyframe();
        }
    }

    fn remove_video_subscriber(&self, identifier: u64) {
        let mailbox = self.lock().video_mailboxes.remove(&identifier);
        if let Some(mailbox) = mailbox {
            mailbox.cancel();
        }
    }

    fn remove_visual_subscriber(&self, identifier: u64) {
        let waiter = self.lock().visual_owners.remove(&identifier).and_then(|owner| owner.waiter);
        if let Some(waiter) = waiter {
            // A caller that stopped waiting has nothing to hear.
            let _ = waiter.send(Err(visual_subscription_closed()));
        }
    }

    /// A shutdown nobody awaits: the teardown is a task of its own.
    fn shut_down_in_background(&self, error: Option<TrailError>) {
        drop(self.begin_shutdown(error));
    }

    /// Stops the hub once. The teardown runs in a task of its own, so it finishes even when the
    /// caller stops waiting.
    fn begin_shutdown(&self, error: Option<TrailError>) -> Teardown {
        let mut state = self.lock();
        if let Some(task) = &state.shutdown_task {
            return task.clone();
        }
        state.stopped = true;
        state.terminal_error = error.clone();
        let mailboxes = state.mailboxes();
        let waiters: Vec<_> = state.visual_owners.values_mut().filter_map(|owner| owner.waiter.take()).collect();
        let should_stop_source = state.source_started;
        state.video_mailboxes.clear();
        state.visual_owners.clear();
        state.latest_configuration = None;
        state.latest_visual_sample = None;
        state.source_started = false;

        let source = self.source.clone();
        let task = tokio::spawn(async move {
            for mailbox in mailboxes {
                mailbox.finish(error.clone().map(ScreenStreamTerminal::producer_failure));
            }
            let visual_error = error.unwrap_or_else(|| {
                TrailError::new(TrailErrorCode::Cancelled, "The Android screen stream hub is closed.")
            });
            for waiter in waiters {
                // A caller that stopped waiting has nothing to hear.
                let _ = waiter.send(Err(visual_error.clone()));
            }
            if !should_stop_source {
                return SessionTeardownReport::clean();
            }
            source.stop().await
        });
        let task = teardown(task);
        state.shutdown_task = Some(task.clone());
        task
    }
}

/// A teardown task every caller can await.
fn teardown(task: tokio::task::JoinHandle<SessionTeardownReport>) -> Teardown {
    task.map(|result| match result {
        Ok(report) => report,
        Err(error) => {
            STREAM.debug("android_stream_teardown_task_failed", &[("cause", LogValue::private(error))]);
            SessionTeardownReport::new(false, Vec::new())
        }
    })
    .boxed()
    .shared()
}

#[async_trait]
impl AndroidScreenStreamHubbing for AndroidScreenStreamHub {
    fn open_screen_stream(&self, geometry: ScreenGeometry) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.open_screen_stream_with_limits(
            geometry,
            ScreenStreamLimits::MAXIMUM_MAILBOX_CHUNKS,
            ScreenStreamLimits::MAXIMUM_MAILBOX_BYTES,
        )
    }

    fn open_screen_stream_with_limits(
        &self,
        geometry: ScreenGeometry,
        maximum_chunks: usize,
        maximum_bytes: usize,
    ) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        let identifier = self.next_identifier();
        let mailbox = {
            let mut state = self.lock();
            state.require_open()?;
            state.declared_geometry = Some(geometry);
            let hub = self.weak.clone();
            let mailbox = Arc::new(AndroidBoundedScreenStreamMailbox::new(
                maximum_chunks,
                maximum_bytes,
                Arc::new(move || {
                    if let Some(hub) = hub.upgrade() {
                        hub.request_keyframe();
                    }
                }),
            ));
            state.video_mailboxes.insert(identifier, mailbox.clone());
            mailbox
        };
        if let Err(error) = self.ensure_source_started() {
            self.remove_video_subscriber(identifier);
            return Err(error);
        }
        mailbox.request_keyframe();
        Ok(Arc::new(AndroidHubScreenStreamSubscription {
            mailbox,
            hub: self.weak.clone(),
            identifier,
            cancelled: AtomicBool::new(false),
        }))
    }

    fn open_visual_observation(
        &self,
        geometry: ScreenGeometry,
    ) -> TrailResult<Box<dyn PlatformVisualObservationSubscription>> {
        let identifier = self.next_identifier();
        {
            let mut state = self.lock();
            state.require_open()?;
            state.declared_geometry = Some(geometry);
            let minimum_sequence = state.visual_sequence.wrapping_add(1);
            state.visual_owners.insert(identifier, VisualOwner { minimum_sequence, asked_at_open: true, waiter: None });
        }
        if let Err(error) = self.ensure_source_started() {
            self.remove_visual_subscriber(identifier);
            return Err(error);
        }
        self.source.request_visual_sample();
        Ok(Box::new(AndroidHubVisualObservationSubscription {
            hub: self.weak.clone(),
            identifier,
            cancelled: AtomicBool::new(false),
        }))
    }

    async fn control_target(
        &self,
        declared_geometry: AndroidGeometryResolver,
    ) -> TrailResult<AndroidStreamControlTarget> {
        let needs_geometry = {
            let state = self.lock();
            state.require_open()?;
            state.declared_geometry.is_none()
        };
        if needs_geometry {
            let geometry = declared_geometry().await?;
            let mut state = self.lock();
            state.require_open()?;
            state.declared_geometry.get_or_insert(geometry);
        }
        self.ensure_source_started()?;
        self.source.control_target().await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.begin_shutdown(None).await
    }

    async fn recover_absence(&self, guest_serial: Option<String>) -> SessionTeardownReport {
        let initial = self.begin_shutdown(None).await;
        if initial.resource_absence_proven {
            return initial;
        }
        let (identifier, flight) = {
            let mut state = self.lock();
            if let Some(proven) = &state.proven_recovery_report {
                return proven.clone();
            }
            if let Some(flight) = &state.recovery_flight {
                flight.clone()
            } else {
                let identifier = self.next_identifier();
                let source = self.source.clone();
                let task = teardown(tokio::spawn(async move { source.recover_absence(guest_serial).await }));
                state.recovery_flight = Some((identifier, task.clone()));
                (identifier, task)
            }
        };
        let report = flight.await;
        let mut state = self.lock();
        if state.recovery_flight.as_ref().is_some_and(|(current, _)| *current == identifier) {
            state.recovery_flight = None;
            if report.resource_absence_proven {
                state.proven_recovery_report = Some(report.clone());
            }
        }
        report
    }
}

fn encoded_sequence_exhausted() -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The Android encoded screen chunk sequence exhausted its sequence space.",
    )
}

fn visual_subscription_closed() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The Android visual observation subscription is closed.")
}

struct AndroidHubScreenStreamSubscription {
    mailbox: Arc<AndroidBoundedScreenStreamMailbox>,
    hub: Weak<AndroidScreenStreamHub>,
    identifier: u64,
    cancelled: AtomicBool,
}

#[async_trait]
impl PlatformScreenStreamSubscription for AndroidHubScreenStreamSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        self.mailbox.next().await
    }

    fn request_keyframe(&self) {
        self.mailbox.request_keyframe();
    }

    fn cancel(&self) {
        if !self.cancelled.swap(true, Ordering::SeqCst)
            && let Some(hub) = self.hub.upgrade()
        {
            hub.remove_video_subscriber(self.identifier);
        }
    }
}

struct AndroidHubVisualObservationSubscription {
    hub: Weak<AndroidScreenStreamHub>,
    identifier: u64,
    cancelled: AtomicBool,
}

#[async_trait]
impl PlatformVisualObservationSubscription for AndroidHubVisualObservationSubscription {
    /// Waits for the next sample. A caller that stops waiting (the future is dropped) leaves at
    /// once: the sample can take seconds (a screenshot over USB).
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        if self.cancelled.load(Ordering::SeqCst) {
            return Err(visual_subscription_closed());
        }
        let Some(hub) = self.hub.upgrade() else {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "Android visual observation is closed."));
        };
        let (receiver, asked_at_open) = {
            let mut state = hub.lock();
            if state.stopped || !state.visual_owners.contains_key(&self.identifier) {
                return Err(state.terminal_error.clone().unwrap_or_else(visual_subscription_closed));
            }
            let cached = state.latest_visual_sample.clone();
            let Some(owner) = state.visual_owners.get_mut(&self.identifier) else {
                return Err(visual_subscription_closed());
            };
            if owner.waiter.as_ref().is_some_and(|waiter| !waiter.is_closed()) {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "An Android visual subscription supports one pending latest call.",
                ));
            }
            let asked_at_open = std::mem::take(&mut owner.asked_at_open);
            if let Some(sample) = cached.filter(|sample| sample.sequence >= owner.minimum_sequence) {
                owner.minimum_sequence = sample.sequence.wrapping_add(1);
                return Ok(sample);
            }
            let (sender, receiver) = oneshot::channel();
            owner.waiter = Some(sender);
            (receiver, asked_at_open)
        };
        // A second request here would leave one sample over: kept for the next `latest`, it would show
        // the screen from before whatever happened in between.
        if !asked_at_open {
            hub.source.request_visual_sample();
        }
        receiver.await.unwrap_or_else(|_| Err(visual_subscription_closed()))
    }

    fn cancel(&self) {
        if !self.cancelled.swap(true, Ordering::SeqCst)
            && let Some(hub) = self.hub.upgrade()
        {
            hub.remove_visual_subscriber(self.identifier);
        }
    }
}
