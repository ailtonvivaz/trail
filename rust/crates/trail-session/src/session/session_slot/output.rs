//! What a lease reads from the device and the input it sends: the screen, Perception, visual
//! samples, synchronized input and the waits that follow it.

use std::sync::{Arc, Mutex, PoisonError};

use tokio_util::sync::CancellationToken;
use trail_application::{ApplicationSurfaceDiagnostics, SessionApplicationContext};
use trail_base::{
    DeviceId, OnDrop, RuntimeClock, RuntimeIdGenerator, SharedClock, SharedIdGenerator, TrailError, TrailErrorCode,
    TrailResult, capability_of, runtime_deadline,
};
use trail_device::{ProtectedScreenConnection, ProtectedScreenKind};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ActionReceipt, ActionTiming, ApplicationPresence, ApplicationPresenceSnapshot, ApplicationSelectionKey,
    ApplicationSurface, DeviceFrameOutputConnection, DeviceFrameSnapshot, DeviceSessionConnection, DirectedTextField,
    ElementGrounding, ElementInputAction, ElementMatchKind, ElementQueryResolver, ElementTarget,
    ElementTargetSelectors, GenerationToken, InputAction, InputActionRequest, InputCompletionPolicy, InputConnection,
    InputOutcome, InteractivePointerEvent, NormalizedPoint, ObservationReference, ObservationSet,
    PerceptionOutputConnection, PerceptionProvenance, PerceptionRequest, PerceptionScope, PerceptionSnapshot,
    PerceptionSnapshotBuilder, PerceptionTreeElementInput, PerformedTouch, PhysicalInputAction, PlatformActionResult,
    PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest, PlatformVisualObservationSubscription,
    PlatformVisualSample, ResolvedElementQuery, ScreenCapture, ScreenInfo, ScreenOutputConnection, ScreenReaderState,
    ScreenReaderStateConnection, ScreenReaderTouch, ScreenTouchAuthor, ScreenTouchEvent, ScreenTouchGesture,
    ScreenTouchHub, ScreenTouchOrigin, ScreenTouchPointer, ScreenVideoDriver, ScrollEngine, SessionClaimKind,
    SessionClientKind, SessionComponentFailure, SignalWait, SynchronizationEngine, SynchronizationMode,
    SynchronizationResult, SynchronizationSignal, SynchronizationTerminal, SynchronizationTiming,
    SynchronizationWaitRequest, TolerantElementRegrounding, TypedFieldReading, UndispatchedInput, VisualObservation,
    VisualObservationReference, VisualOutputConnection, includes_semantic, includes_visual,
};

use super::mutations::{InputExecutionResult, MutationContext, SessionMutationValue};
use super::video_trace::PerformedDispatch;
use super::{
    ClaimRecord, LOG, LeaseIdentity, LeaseRecord, SessionSlot, SlotState, adding_durations, cancellation_error,
    duration,
};
use crate::session::application_focus::{ApplicationFocus, SystemSurfaceCompletion};

static PERCEPTION_LOG: Logger = Logger::new(Area::Runtime, "perception");
static SYNCHRONIZATION_LOG: Logger = Logger::new(Area::Runtime, "synchronization");
static INPUT_LOG: Logger = Logger::new(Area::Runtime, "input");

/// The generation a read runs on, and the capability it reads through.
pub(super) struct OutputContext<C: ?Sized> {
    pub(super) token: GenerationToken,
    pub(super) owner: LeaseRecord,
    pub(super) connection: Arc<dyn DeviceSessionConnection>,
    pub(super) application_context: Option<SessionApplicationContext>,
    pub(super) output: Arc<C>,
}

fn capability_unavailable(message: &'static str, capability: &'static str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("capability", capability)
}

fn screen_unavailable() -> TrailError {
    capability_unavailable("Screen output is unavailable for this Session.", "screen")
}

fn device_frame_unavailable() -> TrailError {
    capability_unavailable("Device frame output is unavailable for this Session.", "deviceFrame")
}

fn perception_unavailable() -> TrailError {
    capability_unavailable("Perception output is unavailable for this Session.", "perception")
}

fn visual_unavailable() -> TrailError {
    capability_unavailable("Visual output is unavailable for this Session.", "visual")
}

fn input_unavailable() -> TrailError {
    capability_unavailable("Input is unavailable for this Session.", "input")
}

fn internal_input_result_missing() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The Input mutation completed without an Input result.")
}

/// The connections a synchronized input acts and observes through.
struct SynchronizationConnections {
    token: GenerationToken,
    application_context: Option<SessionApplicationContext>,
    input: Arc<dyn InputConnection>,
    /// The connection resolves element queries on the Perception tree, so a tolerant match found
    /// there can be retried (`PerceptionTreeElementInput`).
    tolerant_regrounding: bool,
    perception: Option<Arc<dyn PerceptionOutputConnection>>,
    visual: Option<Arc<dyn VisualOutputConnection>>,
}

/// Publishes the touches of one lease's actions to every mirror but the sender's.
#[derive(Clone)]
pub(super) struct TouchPublisher {
    origin: Option<ScreenTouchOrigin>,
    origin_lease_id: String,
    hub: Arc<ScreenTouchHub>,
}

impl TouchPublisher {
    /// The touch a physical action makes, at the moment it is dispatched. Nothing waits on it.
    fn publish_touch(&self, action: &PhysicalInputAction, action_id: &str) {
        let Some(origin) = &self.origin else { return };
        let Some(touch) = PerformedTouch::from_action(action, 0) else { return };
        self.hub.publish(
            &ScreenTouchEvent::Gesture(ScreenTouchGesture::performed(&touch, action_id, origin)),
            &self.origin_lease_id,
        );
    }

    /// A live pointer frame, with every finger and its own phase.
    pub(super) fn publish_pointer(&self, event: &InteractivePointerEvent) {
        let Some(origin) = &self.origin else { return };
        self.hub.publish(
            &ScreenTouchEvent::Pointer(ScreenTouchPointer {
                gesture_id: event.gesture_id.clone(),
                contacts: event.contacts.clone(),
                driver: origin.driver,
                author: Some(origin.author.clone()),
            }),
            &self.origin_lease_id,
        );
    }

    /// What the platform reports it touched for an action whose touch was not known before the
    /// dispatch (an element action, a focus tap, Back's edge swipe), once dispatched.
    fn publish_performed_touches(&self, touches: &[PerformedTouch], action: &InputAction, action_id: &str) {
        let Some(origin) = &self.origin else { return };
        if ScreenTouchGesture::is_known_before_dispatch(action) {
            return;
        }
        for (index, touch) in touches.iter().enumerate() {
            let touch_id = if index == 0 { action_id.to_owned() } else { format!("{action_id}#{}", index + 1) };
            self.hub.publish(
                &ScreenTouchEvent::Gesture(ScreenTouchGesture::performed(touch, touch_id, origin)),
                &self.origin_lease_id,
            );
        }
    }
}

impl SessionSlot {
    pub(super) fn output_in<C: ?Sized + 'static>(
        &self,
        state: &SlotState,
        lease: &LeaseIdentity,
        unavailable: fn() -> TrailError,
    ) -> TrailResult<OutputContext<C>> {
        let (context, owner) = self.ready_lease(state, lease)?;
        let Some(output) = capability_of::<C, _>(&context.connection) else { return Err(unavailable()) };
        Ok(OutputContext {
            token: context.token.clone(),
            owner: owner.clone(),
            connection: context.connection.clone(),
            application_context: context.application_context.clone(),
            output,
        })
    }

    /// The sequence of the last mutation started on this slot.
    pub(crate) fn last_started_mutation_sequence(&self) -> u64 {
        self.lock().last_started_mutation_sequence
    }

    pub(crate) async fn screen_geometry(&self, lease: &LeaseIdentity) -> TrailResult<ScreenInfo> {
        let output = self.output_in::<dyn ScreenOutputConnection>(&self.lock(), lease, screen_unavailable)?;
        let read = async {
            let geometry = output.output.screen_geometry().await?;
            self.validate_completed_output(lease, &output.token)?;
            ScreenInfo::new(
                self.device_id.clone(),
                geometry,
                output.token.session_id.clone(),
                output.token.ordinal,
                self.clock.now(),
            )
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn capture_screenshot(&self, lease: &LeaseIdentity) -> TrailResult<ScreenCapture> {
        let output = self.output_in::<dyn ScreenOutputConnection>(&self.lock(), lease, screen_unavailable)?;
        let read = async {
            let screenshot = output.output.capture_screenshot().await?;
            self.validate_completed_output(lease, &output.token)?;
            ScreenCapture::new(
                self.device_id.clone(),
                screenshot,
                output.token.session_id.clone(),
                output.token.ordinal,
                self.clock.now(),
            )
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn resolve_device_frame(&self, lease: &LeaseIdentity) -> TrailResult<Option<DeviceFrameSnapshot>> {
        let output =
            self.output_in::<dyn DeviceFrameOutputConnection>(&self.lock(), lease, device_frame_unavailable)?;
        let read = async {
            let Some(frame) = output.output.resolve_device_frame().await? else { return Ok(None) };
            self.validate_completed_output(lease, &output.token)?;
            Ok(Some(DeviceFrameSnapshot {
                device_id: self.device_id.clone(),
                frame,
                session_id: output.token.session_id.clone(),
                generation: output.token.ordinal,
                resolved_at_monotonic_nanoseconds: self.clock.now(),
            }))
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    pub(crate) async fn capture_perception_snapshot(
        &self,
        request: &PerceptionRequest,
        lease: &LeaseIdentity,
    ) -> TrailResult<PerceptionSnapshot> {
        let (output, mutation_sequence) = {
            let state = self.lock();
            let output = self.output_in::<dyn PerceptionOutputConnection>(&state, lease, perception_unavailable)?;
            if state.running_mutation.is_some() {
                return Err(self.observation_stale_error("mutation_in_flight"));
            }
            (output, state.last_started_mutation_sequence)
        };
        let snapshot_id = self.make_id("snapshot");
        let read = async {
            // Before the read too: an app the context already puts in the background is refused
            // without paying a read.
            require_foreground_surface(
                &request.application_id,
                output.output.as_ref(),
                output.application_context.as_ref(),
            )
            .await?;
            let started = self.clock.now();
            let observation = output.output.capture_perception(request).await?;
            let captured = self.clock.now();
            require_foreground_surface(
                &request.application_id,
                output.output.as_ref(),
                output.application_context.as_ref(),
            )
            .await?;
            let foreground = self.clock.now();
            {
                let state = self.lock();
                self.completed_output_in(&state, lease, &output.token)?;
                if state.running_mutation.is_some() || state.last_started_mutation_sequence != mutation_sequence {
                    return Err(self.observation_stale_error("mutation_started_during_capture"));
                }
            }
            let snapshot = PerceptionSnapshotBuilder::build(
                observation,
                request,
                PerceptionProvenance {
                    snapshot_id,
                    device_id: self.device_id.clone(),
                    session_id: output.token.session_id.clone(),
                    generation: output.token.ordinal,
                    mutation_sequence,
                    captured_at_monotonic_nanoseconds: self.clock.now(),
                },
            )?;
            let built = self.clock.now();
            PERCEPTION_LOG.debug(
                "snapshot assembly",
                &[
                    ("captureUs", LogValue::public(captured.wrapping_sub(started) / 1_000)),
                    ("foregroundUs", LogValue::public(foreground.wrapping_sub(captured) / 1_000)),
                    ("buildUs", LogValue::public(built.wrapping_sub(foreground) / 1_000)),
                ],
            );
            Ok(snapshot)
        };
        match read.await {
            Ok(snapshot) => Ok(snapshot),
            Err(error) => {
                let named = naming_device_lock(error, &output.connection).await;
                Err(self.handle_output_failure(named, &output.token, &output.owner))
            }
        }
    }

    pub(crate) async fn capture_visual_observation(&self, lease: &LeaseIdentity) -> TrailResult<VisualObservation> {
        let (output, mutation_sequence) = {
            let state = self.lock();
            let output = self.output_in::<dyn VisualOutputConnection>(&state, lease, visual_unavailable)?;
            if state.running_mutation.is_some() {
                return Err(self.observation_stale_error("mutation_in_flight"));
            }
            (output, state.last_started_mutation_sequence)
        };
        let subscription: Arc<dyn PlatformVisualObservationSubscription> =
            match output.output.open_visual_observation().await {
                Ok(subscription) => Arc::from(subscription),
                Err(error) => return Err(self.handle_output_failure(error, &output.token, &output.owner)),
            };
        let _cancel = cancel_on_drop(&subscription);
        let read = async {
            let sample = subscription.latest().await?;
            let state = self.lock();
            self.completed_output_in(&state, lease, &output.token)?;
            if state.running_mutation.is_some() || state.last_started_mutation_sequence != mutation_sequence {
                return Err(self.observation_stale_error("mutation_started_during_capture"));
            }
            Ok(make_visual_observation(sample, &self.device_id, &output.token, mutation_sequence))
        };
        read.await.map_err(|error| self.handle_output_failure(error, &output.token, &output.owner))
    }

    /// The application an operation acts on or reads, fenced by the context's revision.
    pub(crate) async fn operation_focus(
        &self,
        requested: Option<&str>,
        reading: bool,
        lease: &LeaseIdentity,
    ) -> TrailResult<ApplicationFocus> {
        let (application_context, connection) = {
            let state = self.lock();
            self.validate(&state, lease)?;
            let Some(ready) = state.ready.as_ref() else { return Err(self.stale_session_error()) };
            (ready.application_context.clone(), ready.connection.clone())
        };
        let Some(context) = application_context else {
            let Some(requested) = requested else {
                return Err(capability_unavailable(
                    "Foreground application context is unavailable for this session.",
                    "applicationContext",
                ));
            };
            return Ok(ApplicationFocus::unobserved(requested.to_owned()));
        };
        let snapshot = context.operation_snapshot(&lease.selection, requested).await?;
        self.validate(&self.lock(), lease)?;
        match ApplicationFocus::of(&snapshot, requested, reading, &context) {
            Ok(focus) => Ok(focus),
            Err(error) => Err(naming_device_lock(error, &connection).await),
        }
    }

    /// Refuses a read of an application that draws no screen (in the background or not running).
    /// Returns its presence, `None` when the Session has no application context to tell.
    pub(crate) async fn require_readable_application(
        &self,
        application_id: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<Option<ApplicationPresence>> {
        let (token, application_context) = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            (context.token.clone(), context.application_context.clone())
        };
        let Some(application_context) = application_context else { return Ok(None) };
        let Some(presence) = application_context.presence_for_reading(application_id).await else { return Ok(None) };
        self.validate_completed_output(lease, &token)?;
        if let Some(error) = unreadable_application_error(application_id, &presence) {
            return Err(error);
        }
        Ok(Some(presence.presence))
    }

    /// The device's screen reader (`None`: the platform has none).
    pub(crate) async fn screen_reader_state(&self, lease: &LeaseIdentity) -> TrailResult<Option<ScreenReaderState>> {
        let connection = {
            let state = self.lock();
            let (context, _) = self.ready_lease(&state, lease)?;
            context.connection.clone()
        };
        let Some(reader) = capability_of::<dyn ScreenReaderStateConnection, _>(&connection) else { return Ok(None) };
        reader.screen_reader_state().await
    }

    pub(super) fn touch_publisher(&self, state: &SlotState, lease: &LeaseIdentity) -> TouchPublisher {
        let origin = state.ready.as_ref().and_then(|ready| ready.leases.get(&lease.lease_id)).map(|record| {
            let owner = &record.owner;
            ScreenTouchOrigin {
                driver: if owner.client_kind == SessionClientKind::Desktop {
                    ScreenVideoDriver::Human
                } else {
                    ScreenVideoDriver::Agent
                },
                author: ScreenTouchAuthor {
                    kind: owner.client_kind,
                    instance_id: owner.client_instance_id.clone(),
                    name: owner.client_name.clone(),
                },
            }
        });
        TouchPublisher { origin, origin_lease_id: lease.lease_id.clone(), hub: self.touch_hub.clone() }
    }

    /// `screen_reader` is the reader as read before the action (`ScreenReaderTouch`): with it on, an
    /// element's double tap or long press first touches the element, as a person does.
    /// `known_screen` is the reading the action was decided on, taken as the screen before it when
    /// nothing changed the device since.
    pub(crate) async fn perform_input(
        &self,
        request: InputActionRequest,
        focus: Option<ApplicationFocus>,
        screen_reader: Option<ScreenReaderState>,
        known_screen: Option<Arc<PerceptionSnapshot>>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ActionReceipt> {
        if !request.retried {
            self.record_video_action(&request.action, lease);
        }
        if request.completion.mode == SynchronizationMode::Dispatch
            && matches!(request.action, InputAction::Physical(_))
        {
            return self.perform_dispatch_input(request, focus, lease).await;
        }

        let connections = self.synchronization_connections(&request, lease)?;
        if let Some(focus) = &focus {
            focus.confirm().await?;
        }
        let application_id =
            focus.as_ref().map(|focus| focus.identifier.clone()).or_else(|| request.completion.application_id.clone());
        let perception_request = application_id.as_deref().map(PerceptionRequest::new).transpose()?;
        let deadline = runtime_deadline(request.completion.timeout_nanoseconds(), self.clock.as_ref());
        let touches = self.touch_publisher(&self.lock(), lease);
        let label = format!("input.{}", request.action.summary().kind.as_str());
        let run = SynchronizedInput {
            request: request.clone(),
            focus,
            screen_reader,
            known_screen,
            application_id,
            perception_request,
            deadline,
            device_id: self.device_id.clone(),
            token: connections.token,
            clock: self.clock.clone(),
            id_generator: self.id_generator.clone(),
            application_context: connections.application_context,
            selection: lease.selection.clone(),
            touches,
            last_touch: self.last_touch.clone(),
            input: connections.input,
            tolerant_regrounding: connections.tolerant_regrounding,
            perception: connections.perception,
            visual: connections.visual,
        };
        let completion = self.enqueue_mutation(lease, &label, true, false, move |context| run.perform(context)).await?;
        let SessionMutationValue::Input(result) = completion.value else { return Err(internal_input_result_missing()) };
        self.record_performed_touches(&result.dispatches, &request.action, lease);
        let synchronization = result.synchronization.as_ref();
        if matches!(request.action, InputAction::Physical(PhysicalInputAction::Back { best_effort: true }))
            && synchronization.map(|synchronization| synchronization.changed) != Some(true)
            // Interrupted by retirement: the gesture was dispatched, its effect is unknown.
            && synchronization.and_then(|synchronization| synchronization.failure_code) != Some(TrailErrorCode::SessionStale)
        {
            return Err(TrailError::new(
                synchronization
                    .and_then(|synchronization| synchronization.failure_code)
                    .unwrap_or(TrailErrorCode::Timeout),
                "The best-effort iOS Back gesture produced no observable change.",
            )
            .detail("actionId", request.action_id.as_str()));
        }
        let total = duration(completion.enqueued_at, completion.finished_at);
        let queue = duration(completion.enqueued_at, completion.started_at);
        let InputExecutionResult { platform, synchronization, runtime_grounding_nanoseconds, typed_field, .. } =
            *result;
        let summary = request.action.summary();
        Ok(ActionReceipt {
            action_id: request.action_id,
            device_id: lease.token.device_id.clone(),
            session_id: completion.receipt.session_id,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            kind: summary.kind,
            scope: summary.scope,
            outcome: InputOutcome::Performed,
            action: summary,
            resolution: platform.resolution,
            timing: ActionTiming {
                queue_nanoseconds: queue,
                resolution_nanoseconds: adding_durations(
                    runtime_grounding_nanoseconds,
                    platform.resolution_nanoseconds,
                ),
                dispatch_nanoseconds: platform.dispatch_nanoseconds,
                total_nanoseconds: total,
            },
            synchronization: synchronization.map(Box::new),
            typed_field,
            scroll: None,
            screen_reader: None,
        })
    }

    async fn perform_dispatch_input(
        &self,
        request: InputActionRequest,
        focus: Option<ApplicationFocus>,
        lease: &LeaseIdentity,
    ) -> TrailResult<ActionReceipt> {
        let InputAction::Physical(action) = request.action.clone() else { return Err(internal_input_result_missing()) };
        let (input, touches) = {
            let state = self.lock();
            let input = self.input_connection_in(&state, lease)?;
            (input, self.touch_publisher(&state, lease))
        };
        let label = format!("input.{}", request.action.summary().kind.as_str());
        let platform_request = physical_platform_request(&request, &action);
        let operation_request = request.clone();
        let clock = self.clock.clone();
        let last_touch = self.last_touch.clone();
        let completion = self
            .enqueue_mutation(lease, &label, true, false, move |_| async move {
                if let Some(focus) = &focus {
                    focus.check()?;
                }
                touches.publish_touch(&action, &operation_request.action_id);
                let platform_started_at = clock.now();
                let platform = input.perform_input(platform_request).await?;
                last_touch.record(&operation_request.action, &platform, clock.as_ref());
                touches.publish_performed_touches(
                    &platform.touches,
                    &operation_request.action,
                    &operation_request.action_id,
                );
                let dispatches =
                    vec![PerformedDispatch { started_at: platform_started_at, touches: platform.touches.clone() }];
                Ok(SessionMutationValue::Input(Box::new(InputExecutionResult {
                    platform,
                    dispatches,
                    synchronization: None,
                    runtime_grounding_nanoseconds: 0,
                    post_action_failure_code: None,
                    typed_field: None,
                })))
            })
            .await?;
        let SessionMutationValue::Input(result) = completion.value else { return Err(internal_input_result_missing()) };
        self.record_performed_touches(&result.dispatches, &request.action, lease);
        let total = duration(completion.enqueued_at, completion.finished_at);
        let queue = duration(completion.enqueued_at, completion.started_at);
        let platform = result.platform;
        let summary = request.action.summary();
        Ok(ActionReceipt {
            action_id: request.action_id,
            device_id: lease.token.device_id.clone(),
            session_id: completion.receipt.session_id,
            generation: completion.receipt.generation,
            sequence: completion.receipt.sequence,
            kind: summary.kind,
            scope: summary.scope,
            outcome: InputOutcome::Performed,
            action: summary,
            resolution: platform.resolution,
            timing: ActionTiming {
                queue_nanoseconds: queue,
                resolution_nanoseconds: platform.resolution_nanoseconds,
                dispatch_nanoseconds: platform.dispatch_nanoseconds,
                total_nanoseconds: total,
            },
            synchronization: None,
            typed_field: None,
            scroll: None,
            screen_reader: None,
        })
    }

    pub(crate) async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
        lease: &LeaseIdentity,
    ) -> TrailResult<SynchronizationResult> {
        // An image-only provider can observe the whole display without an app context. Any app,
        // semantic baseline or selection still requires a resolved target.
        let observes_display = {
            let state = self.lock();
            self.validate(&state, lease)?;
            request.policy.signal == SynchronizationSignal::Visual
                && request.application_id.is_none()
                && request.baseline.is_none()
                && state.ready.as_ref().is_none_or(|ready| ready.application_context.is_none())
                && !state.selections.contains_key(&lease.selection)
        };
        let focus = if observes_display {
            None
        } else {
            Some(self.operation_focus(request.application_id.as_deref(), false, lease).await?)
        };
        let deadline = runtime_deadline(request.policy.timeout_nanoseconds(), self.clock.as_ref());
        if let (Some(reference), Some(focus)) = (&request.baseline, &focus) {
            self.validate_observation_reference(reference, &focus.identifier, lease)?;
        }
        if let Some(reference) = &request.visual_baseline {
            self.validate_visual_reference(reference, lease)?;
        }
        let semantic_request = match &focus {
            Some(focus) if includes_semantic(request.policy.signal) => {
                Some(PerceptionRequest::new(focus.identifier.as_str())?)
            }
            _ => None,
        };
        let semantic_baseline = match &semantic_request {
            Some(semantic_request) => Some(Arc::new(self.capture_perception_snapshot(semantic_request, lease).await?)),
            None => None,
        };
        if let Some(reference) = &request.baseline
            && semantic_baseline.as_ref().map(|baseline| baseline.semantic_fingerprint.as_str())
                != Some(reference.semantic_fingerprint.as_str())
        {
            return Err(self.observation_stale_error("baseline_fingerprint_changed"));
        }
        let visual_connection = if includes_visual(request.policy.signal) {
            Some(self.output_in::<dyn VisualOutputConnection>(&self.lock(), lease, visual_unavailable)?.output)
        } else {
            None
        };
        let visual_subscription: Option<Arc<dyn PlatformVisualObservationSubscription>> = match &visual_connection {
            Some(connection) => Some(Arc::from(connection.open_visual_observation().await?)),
            None => None,
        };
        let _cancel = visual_subscription.as_ref().map(cancel_on_drop);
        let visual_baseline = match &visual_subscription {
            Some(subscription) => {
                let sample = latest_visual_sample(subscription.as_ref(), deadline, self.clock.as_ref(), None).await?;
                Some(make_visual_observation(
                    sample,
                    &self.device_id,
                    &lease.token,
                    self.last_started_mutation_sequence(),
                ))
            }
            None => None,
        };
        if let Some(reference) = &request.visual_baseline
            && visual_baseline.as_ref().map(VisualObservation::fingerprint) != Some(reference.fingerprint.as_str())
        {
            return Err(self.observation_stale_error("visual_baseline_fingerprint_changed"));
        }
        if let Some(focus) = &focus {
            focus.confirm().await?;
        }
        let (focus, semantic_request, visual_subscription) = (&focus, &semantic_request, &visual_subscription);
        let observe = move || async move {
            if let Some(focus) = focus {
                focus.confirm().await?;
            }
            let semantic = match semantic_request {
                Some(semantic_request) => {
                    Some(Arc::new(self.capture_perception_snapshot(semantic_request, lease).await?))
                }
                None => None,
            };
            let visual = match visual_subscription {
                Some(subscription) => {
                    let sample =
                        latest_visual_sample(subscription.as_ref(), deadline, self.clock.as_ref(), None).await?;
                    Some(make_visual_observation(
                        sample,
                        &self.device_id,
                        &lease.token,
                        self.last_started_mutation_sequence(),
                    ))
                }
                None => None,
            };
            if let Some(focus) = focus {
                focus.confirm().await?;
            }
            Ok(ObservationSet { semantic, visual })
        };
        let wait = SignalWait {
            semantic_baseline,
            semantic_baseline_reference: request.baseline.clone(),
            visual_baseline,
            visual_baseline_reference: request.visual_baseline.clone(),
            // A settled wait with no baseline from the caller answers "is the screen still?": the
            // baseline taken here is just the first read, so no change is owed to it.
            requires_change: request.policy.mode != SynchronizationMode::Settled
                || request.baseline.is_some()
                || request.visual_baseline.is_some(),
            ..SignalWait::new(request.policy.clone(), deadline)
        };
        Ok(SynchronizationEngine::observe_signals(wait, self.clock.as_ref(), observe).await)
    }

    fn validate_observation_reference(
        &self,
        reference: &ObservationReference,
        application_id: &str,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let last_started = self.last_started_mutation_sequence();
        if reference.device_id != self.device_id
            || reference.application_id != application_id
            || reference.session_id != lease.token.session_id
            || reference.generation != lease.token.ordinal
            || reference.mutation_sequence != last_started
        {
            return Err(self.observation_stale_error("baseline_provenance_changed"));
        }
        Ok(())
    }

    fn validate_visual_reference(
        &self,
        reference: &VisualObservationReference,
        lease: &LeaseIdentity,
    ) -> TrailResult<()> {
        let last_started = self.last_started_mutation_sequence();
        if reference.device_id != self.device_id
            || reference.session_id != lease.token.session_id
            || reference.generation != lease.token.ordinal
            || reference.mutation_sequence != last_started
        {
            return Err(self.observation_stale_error("visual_baseline_provenance_changed"));
        }
        Ok(())
    }

    pub(super) fn input_connection_in(
        &self,
        state: &SlotState,
        lease: &LeaseIdentity,
    ) -> TrailResult<Arc<dyn InputConnection>> {
        let (context, _) = self.ready_lease(state, lease)?;
        let Some(input) = capability_of::<dyn InputConnection, _>(&context.connection) else {
            return Err(input_unavailable());
        };
        let mut conflicting: Vec<&ClaimRecord> = context
            .claims
            .values()
            .filter(|claim| claim.kind == SessionClaimKind::InteractiveInput && claim.lease_id != lease.lease_id)
            .collect();
        if !conflicting.is_empty() {
            conflicting.sort_by(|lhs, rhs| lhs.owner_id.cmp(&rhs.owner_id));
            let mut error =
                TrailError::new(TrailErrorCode::ClaimConflict, "Interactive input is owned by another Session lease.");
            for claim in conflicting {
                error = error.detail("holderOwnerId", claim.owner_id.as_str());
            }
            return Err(error);
        }
        Ok(input)
    }

    fn synchronization_connections(
        &self,
        request: &InputActionRequest,
        lease: &LeaseIdentity,
    ) -> TrailResult<SynchronizationConnections> {
        let state = self.lock();
        let (context, _) = self.ready_lease(&state, lease)?;
        let Some(input) = capability_of::<dyn InputConnection, _>(&context.connection) else {
            return Err(input_unavailable());
        };
        let requires_perception = match &request.action {
            InputAction::Element(_) => true,
            InputAction::Physical(_) => includes_semantic(request.completion.signal),
        };
        let perception = capability_of::<dyn PerceptionOutputConnection, _>(&context.connection);
        if requires_perception && perception.is_none() {
            return Err(capability_unavailable(
                "Perception output is unavailable for synchronized Input.",
                "perception",
            ));
        }
        let visual = capability_of::<dyn VisualOutputConnection, _>(&context.connection);
        let observes_visual = includes_visual(request.completion.signal);
        if observes_visual && visual.is_none() {
            return Err(capability_unavailable("Visual output is unavailable for synchronized Input.", "visual"));
        }
        Ok(SynchronizationConnections {
            token: context.token.clone(),
            application_context: context.application_context.clone(),
            tolerant_regrounding: capability_of::<dyn PerceptionTreeElementInput, _>(&context.connection).is_some(),
            input,
            perception,
            visual: if observes_visual { visual } else { None },
        })
    }
}

/// Everything a synchronized input runs with, taken before it is queued.
/// When the last action that touched the screen ended, for the touch a screen reader must not join to
/// it.
#[derive(Default)]
pub(super) struct LastTouch(Mutex<Option<u64>>);

impl LastTouch {
    fn ended_at(&self) -> Option<u64> {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn record(&self, action: &InputAction, platform: &PlatformActionResult, clock: &dyn RuntimeClock) {
        let touched = !platform.touches.is_empty()
            || matches!(action, InputAction::Physical(action) if PerformedTouch::from_action(action, 0).is_some());
        if touched {
            *self.0.lock().unwrap_or_else(PoisonError::into_inner) = Some(clock.now());
        }
    }
}

struct SynchronizedInput {
    request: InputActionRequest,
    focus: Option<ApplicationFocus>,
    screen_reader: Option<ScreenReaderState>,
    known_screen: Option<Arc<PerceptionSnapshot>>,
    application_id: Option<String>,
    perception_request: Option<PerceptionRequest>,
    deadline: u64,
    device_id: DeviceId,
    token: GenerationToken,
    clock: SharedClock,
    id_generator: SharedIdGenerator,
    application_context: Option<SessionApplicationContext>,
    selection: ApplicationSelectionKey,
    touches: TouchPublisher,
    last_touch: Arc<LastTouch>,
    input: Arc<dyn InputConnection>,
    tolerant_regrounding: bool,
    perception: Option<Arc<dyn PerceptionOutputConnection>>,
    visual: Option<Arc<dyn VisualOutputConnection>>,
}

impl SynchronizedInput {
    /// The mutation: grounding, the visual baseline, the dispatch, then the settle. Retirement
    /// cancels it through `context.cancelled`: before the dispatch the input fails as cancelled;
    /// once dispatched it happened, and its settle reports `session_stale` instead.
    async fn perform(self, context: MutationContext) -> TrailResult<SessionMutationValue> {
        let Self {
            request,
            focus,
            screen_reader,
            known_screen,
            application_id,
            perception_request,
            deadline,
            device_id,
            token,
            clock,
            id_generator,
            application_context,
            selection,
            touches,
            last_touch,
            input,
            tolerant_regrounding,
            perception,
            visual,
        } = self;
        // Only a scroll's own swipe gets the scroll's patience; the reading a plan step decided on
        // (`decided_on`) only spares the grounding read.
        let unchanged_patience = known_screen.is_some().then_some(ScrollEngine::UNCHANGED_PATIENCE_NANOSECONDS);
        if clock.now() >= deadline {
            return Err(TrailError::new(
                TrailErrorCode::Timeout,
                "The synchronized action exhausted its deadline before grounding.",
            )
            .generation_intact());
        }
        let visual_subscription: Option<Arc<dyn PlatformVisualObservationSubscription>> = match &visual {
            Some(visual) => Some(Arc::from(visual.open_visual_observation().await?)),
            None => None,
        };
        let _cancel = visual_subscription.as_ref().map(cancel_on_drop);

        let grounding_started_at = clock.now();
        // Grounding in the Runtime resolves the query against the same Perception snapshot the
        // caller reads, so what the snapshot shows and what the tap reaches are one element (iOS:
        // the host accessibility tree for both). A platform that resolves on its own surface
        // (Android's Runner) needs no snapshot before the action. A multi-finger element action
        // always grounds here: it needs the element's frame to turn into a physical gesture,
        // whatever the platform's own resolver.
        let grounds_in_runtime = match &request.action {
            InputAction::Element(element) => {
                input.element_grounding() == ElementGrounding::Runtime || element.is_multi_touch()
            }
            InputAction::Physical(_) => false,
        };
        // `dispatch` returns right after the action and never compares, whatever the signal says,
        // so it has no use for a baseline either.
        let needs_perception_baseline = grounds_in_runtime
            || (request.completion.mode != SynchronizationMode::Dispatch
                && includes_semantic(request.completion.signal));
        let snapshots = SnapshotSource {
            device_id: &device_id,
            token: &token,
            clock: clock.as_ref(),
            id_generator: id_generator.as_ref(),
        };
        // A scroll's swipe, else the reading the caller decided the action on, when nothing changed
        // the device since and it is the same application's.
        let decided_on = request.decided_on.clone().filter(|screen| {
            perception_request.as_ref().is_some_and(|request| request.application_id == screen.application_id)
        });
        let known_screen = known_screen.or(decided_on).filter(|screen| {
            screen.session_id == token.session_id
                && screen.generation == token.ordinal
                && screen.mutation_sequence == context.prior_sequence
        });
        let grounding_baseline = match (&perception, &perception_request) {
            _ if needs_perception_baseline && known_screen.is_some() => known_screen,
            (Some(perception), Some(perception_request)) if needs_perception_baseline => Some(Arc::new(
                snapshots
                    .capture(
                        perception.as_ref(),
                        perception_request,
                        context.prior_sequence,
                        application_context.as_ref(),
                        Some(&context.cancelled),
                    )
                    .await?,
            )),
            _ => None,
        };
        let platform_request = match &request.action {
            InputAction::Element(action) => {
                let Some(application_id) = application_id.as_deref() else {
                    return Err(TrailError::new(
                        TrailErrorCode::ApplicationNotForeground,
                        "Semantic input did not resolve an application.",
                    ));
                };
                if !grounds_in_runtime {
                    // The platform resolves the query on its own surface.
                    ungrounded_platform_request(&request, action, application_id)?
                } else {
                    let Some(baseline) = &grounding_baseline else {
                        return Err(capability_unavailable_without_detail(
                            "Element Input requires Perception output for grounding.",
                        ));
                    };
                    grounded_platform_request(&request, action, application_id, baseline)
                        .map_err(UndispatchedInput::mark)?
                }
            }
            InputAction::Physical(action) => physical_platform_request(&request, action),
        };
        let semantic_baseline =
            if includes_semantic(request.completion.signal) { grounding_baseline.clone() } else { None };
        // The baseline the visual signal compares against is read before anything is sent. A
        // device whose sample takes longer than the wait can afford (a screenshot over USB) never
        // gets a baseline (it may take half the wait): with a semantic signal beside it the wait
        // goes on without the visual one, and without it nothing was sent, so the action fails
        // untouched.
        let (visual_baseline, settle_subscription, settle_policy) = match &visual_subscription {
            Some(subscription) => {
                let baseline_deadline = visual_baseline_deadline(clock.now(), deadline);
                match latest_visual_sample(
                    subscription.as_ref(),
                    baseline_deadline,
                    clock.as_ref(),
                    Some(&context.cancelled),
                )
                .await
                {
                    Ok(sample) => (
                        Some(make_visual_observation(sample, &device_id, &token, context.prior_sequence)),
                        Some(subscription.clone()),
                        request.completion.clone(),
                    ),
                    Err(error) if error.code == TrailErrorCode::Timeout => {
                        let Some(semantic_only) = request.completion.dropping_visual_signal() else {
                            return Err(before_dispatch(error).generation_intact());
                        };
                        SYNCHRONIZATION_LOG
                            .debug("visual_baseline_unavailable", &[("continuing", LogValue::public("semantic"))]);
                        (None, None, semantic_only)
                    }
                    Err(error) => return Err(error),
                }
            }
            None => (None, None, request.completion.clone()),
        };
        let grounding_finished_at = clock.now();
        if grounding_finished_at >= deadline {
            return Err(TrailError::new(
                TrailErrorCode::Timeout,
                "The synchronized action exhausted its deadline before dispatch.",
            )
            .generation_intact());
        }
        if let Some(focus) = &focus {
            focus.check()?;
        }
        if let InputAction::Physical(action) = &request.action {
            touches.publish_touch(action, &request.action_id);
        }
        if ScreenReaderTouch::touches_element(&platform_request, screen_reader.as_ref())
            && let Some(touched_at) = last_touch.ended_at()
        {
            tokio::select! {
                biased;
                () = context.cancelled.cancelled() => return Err(cancellation_error()),
                () = clock.sleep_until(touched_at.saturating_add(ScreenReaderTouch::FOCUS_SETTLE_NANOSECONDS)) => {}
            }
            if let Some(focus) = &focus {
                focus.check()?;
            }
        }
        let mut dispatches = Vec::new();
        if let Some(focus_request) = ScreenReaderTouch::focus_request(&platform_request, screen_reader.as_ref()) {
            // The reader's double tap acts on the element that has its focus: a person touches the
            // element first, then waits out the double-tap window.
            let focus_started_at = clock.now();
            let focused = input.perform_input(focus_request).await?;
            dispatches.push(PerformedDispatch { started_at: focus_started_at, touches: focused.touches.clone() });
            touches.publish_performed_touches(
                &focused.touches,
                &request.action,
                &format!("{}#focus", request.action_id),
            );
            let settled_at = runtime_deadline(ScreenReaderTouch::FOCUS_SETTLE_NANOSECONDS, clock.as_ref());
            tokio::select! {
                biased;
                () = context.cancelled.cancelled() => return Err(cancellation_error()),
                () = clock.sleep_until(settled_at) => {}
            }
            if let Some(focus) = &focus {
                focus.check()?;
            }
        }
        let platform_started_at = clock.now();
        let platform = perform_element_matching_input(
            platform_request.clone(),
            &ElementMatching {
                focus: focus.as_ref(),
                request: &request,
                application_id: application_id.as_deref(),
                grounding_baseline: grounding_baseline.as_deref(),
                input: input.as_ref(),
                tolerant_regrounding,
                perception: perception.as_deref(),
                perception_request: perception_request.as_ref(),
                snapshots: &snapshots,
                mutation_sequence: context.prior_sequence,
                cancelled: Some(&context.cancelled),
            },
        )
        .await?;
        last_touch.record(&request.action, &platform, clock.as_ref());
        dispatches.push(PerformedDispatch { started_at: platform_started_at, touches: platform.touches.clone() });
        touches.publish_performed_touches(&platform.touches, &request.action, &request.action_id);

        let synchronization = if request.completion.mode == SynchronizationMode::Dispatch {
            None
        } else {
            let settle_started_at = clock.now();
            let system_surface = SystemSurfaceCompletion::new(focus.as_ref(), &request.action, &selection);
            let reads = SettleReads {
                semantic: includes_semantic(request.completion.signal),
                perception: perception.as_deref(),
                perception_request: perception_request.as_ref(),
                system_surface: system_surface.as_ref(),
                settle_subscription: settle_subscription.as_deref(),
                application_context: application_context.as_ref(),
                snapshots: &snapshots,
                mutation_sequence: context.sequence,
                deadline,
            };
            let reads = &reads;
            let wait = SignalWait {
                semantic_baseline: semantic_baseline.clone(),
                visual_baseline: visual_baseline.clone(),
                expects_application_to_leave: expects_application_to_leave(&request.action),
                unchanged_patience,
                ..SignalWait::new(settle_policy.clone(), deadline)
            };
            let observed = SynchronizationEngine::observe_signals(wait, clock.as_ref(), move || reads.observe());
            Some(tokio::select! {
                biased;
                // Only retirement cancels a running mutation (a caller's cancellation never does).
                // The action was already dispatched and acknowledged: it happened. What it did to
                // the screen can no longer be observed on this generation, so the receipt says so
                // instead of the whole action failing as stale.
                () = context.cancelled.cancelled() => interrupted_synchronization(
                    &settle_policy,
                    semantic_baseline.as_deref(),
                    visual_baseline.as_ref(),
                    settle_started_at,
                    clock.now(),
                ),
                result = observed => result,
            })
        };
        let editor = match (&platform_request.action, &grounding_baseline) {
            (PlatformInputAction::Element(action), Some(grounding_baseline))
                if platform_request.grounding.is_some()
                    && platform.resolution.as_ref().and_then(|resolution| resolution.target.as_ref())
                        == Some(action.target()) =>
            {
                DirectedTextField::new(action.target(), grounding_baseline)
            }
            _ => None,
        };
        // Only when the completion already read the screen after the last key: echo the field from
        // that read. The action never reads the field on its own and never judges it: an input
        // mask may format the text, a field may filter it.
        let typed_field = match &editor {
            Some(editor) if request.action.enters_text() => TypedFieldReading::read(editor, synchronization.as_ref()),
            _ => None,
        };
        let post_action_failure_code = synchronization
            .as_ref()
            .filter(|synchronization| !synchronization.failure_contained)
            .and_then(|synchronization| synchronization.failure_code);
        Ok(SessionMutationValue::Input(Box::new(InputExecutionResult {
            platform,
            dispatches,
            synchronization,
            runtime_grounding_nanoseconds: duration(grounding_started_at, grounding_finished_at),
            post_action_failure_code,
            typed_field,
        })))
    }
}

/// The reads of the settle that follows a synchronized input.
struct SettleReads<'a> {
    semantic: bool,
    perception: Option<&'a dyn PerceptionOutputConnection>,
    perception_request: Option<&'a PerceptionRequest>,
    system_surface: Option<&'a SystemSurfaceCompletion>,
    settle_subscription: Option<&'a dyn PlatformVisualObservationSubscription>,
    application_context: Option<&'a SessionApplicationContext>,
    snapshots: &'a SnapshotSource<'a>,
    mutation_sequence: u64,
    deadline: u64,
}

impl SettleReads<'_> {
    async fn observe(&self) -> TrailResult<ObservationSet> {
        let semantic = match (self.semantic, self.perception, self.perception_request) {
            (true, Some(perception), Some(perception_request)) => {
                let read = |target: PerceptionRequest| async move {
                    self.snapshots
                        .capture(perception, &target, self.mutation_sequence, self.application_context, None)
                        .await
                        .map(Arc::new)
                };
                Some(match self.system_surface {
                    Some(system_surface) => system_surface.capture(read).await?,
                    None => read(perception_request.clone()).await?,
                })
            }
            _ => None,
        };
        let visual = match self.settle_subscription {
            Some(subscription) => {
                let sample = latest_visual_sample(subscription, self.deadline, self.snapshots.clock, None).await?;
                Some(make_visual_observation(
                    sample,
                    self.snapshots.device_id,
                    self.snapshots.token,
                    self.mutation_sequence,
                ))
            }
            None => None,
        };
        Ok(ObservationSet { semantic, visual })
    }
}

/// Who a Perception snapshot taken inside a mutation is attributed to.
struct SnapshotSource<'a> {
    device_id: &'a DeviceId,
    token: &'a GenerationToken,
    clock: &'a dyn RuntimeClock,
    id_generator: &'a dyn RuntimeIdGenerator,
}

impl SnapshotSource<'_> {
    /// Reads Perception for `request`. `cancelled`, when given, makes a retirement that lands
    /// during the read fail it as cancelled.
    async fn capture(
        &self,
        output: &dyn PerceptionOutputConnection,
        request: &PerceptionRequest,
        mutation_sequence: u64,
        application_context: Option<&SessionApplicationContext>,
        cancelled: Option<&CancellationToken>,
    ) -> TrailResult<PerceptionSnapshot> {
        let observation = output.capture_perception(request).await?;
        if cancelled.is_some_and(CancellationToken::is_cancelled) {
            return Err(cancellation_error());
        }
        require_foreground_surface(&request.application_id, output, application_context).await?;
        PerceptionSnapshotBuilder::build(
            observation,
            request,
            PerceptionProvenance {
                snapshot_id: self.id_generator.make_id("snapshot"),
                device_id: self.device_id.clone(),
                session_id: self.token.session_id.clone(),
                generation: self.token.ordinal,
                mutation_sequence,
                captured_at_monotonic_nanoseconds: self.clock.now(),
            },
        )
    }
}

/// What an element action needs to fall back on a tolerant match when the platform misses the
/// exact one.
struct ElementMatching<'a> {
    focus: Option<&'a ApplicationFocus>,
    request: &'a InputActionRequest,
    application_id: Option<&'a str>,
    grounding_baseline: Option<&'a PerceptionSnapshot>,
    input: &'a dyn InputConnection,
    tolerant_regrounding: bool,
    perception: Option<&'a dyn PerceptionOutputConnection>,
    perception_request: Option<&'a PerceptionRequest>,
    snapshots: &'a SnapshotSource<'a>,
    mutation_sequence: u64,
    cancelled: Option<&'a CancellationToken>,
}

/// Sends `platform_request`. An element action the platform cannot find on the exact query is
/// retried once on the tolerant match the Perception tree offers, when the platform resolves on
/// that tree.
async fn perform_element_matching_input(
    platform_request: PlatformInputActionRequest,
    matching: &ElementMatching<'_>,
) -> TrailResult<PlatformActionResult> {
    let InputAction::Element(action) = &matching.request.action else {
        return matching.input.perform_input(platform_request).await;
    };
    let error = match matching.input.perform_input(platform_request).await {
        Ok(result) => {
            if result.resolution.as_ref().is_some_and(|resolution| resolution.matched_by.is_some()) {
                return Ok(result);
            }
            let kind = matching
                .grounding_baseline
                .and_then(|baseline| TolerantElementRegrounding::match_kind(action.query(), baseline))
                .unwrap_or(ElementMatchKind::Exact);
            return Ok(result.matched(kind));
        }
        Err(error) if error.code == TrailErrorCode::TargetNotFound => error,
        Err(error) => return Err(error),
    };
    let (true, Some(application_id), Some(perception), Some(perception_request)) =
        (matching.tolerant_regrounding, matching.application_id, matching.perception, matching.perception_request)
    else {
        return Err(error);
    };
    let snapshot = match matching
        .snapshots
        .capture(perception, perception_request, matching.mutation_sequence, None, matching.cancelled)
        .await
    {
        Ok(snapshot) => snapshot,
        Err(read_error) => {
            INPUT_LOG.debug(
                "tolerant_regrounding_unavailable",
                &[
                    ("actionId", LogValue::id(&matching.request.action_id)),
                    ("error.code", LogValue::public(read_error.code)),
                ],
            );
            return Err(read_error);
        }
    };
    let Some(retry) = TolerantElementRegrounding::retry_request(matching.request, application_id, &snapshot)? else {
        return Err(error);
    };
    INPUT_LOG.debug(
        "tolerant_regrounding",
        &[("actionId", LogValue::id(&matching.request.action_id)), ("snapshotId", LogValue::id(&snapshot.snapshot_id))],
    );
    if let Some(focus) = matching.focus {
        focus.check()?;
    }
    Ok(matching.input.perform_input(retry).await?.matched(ElementMatchKind::Tolerant))
}

fn capability_unavailable_without_detail(message: &'static str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
}

fn physical_platform_request(request: &InputActionRequest, action: &PhysicalInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: request.action_id.clone(),
        action: PlatformInputAction::Physical(action.clone()),
        grounding: None,
        scrolls_past_screen_reader: request.scrolls_past_screen_reader,
        deadline: request.deadline,
    }
}

fn grounded_platform_request(
    request: &InputActionRequest,
    action: &ElementInputAction,
    application_id: &str,
    snapshot: &PerceptionSnapshot,
) -> TrailResult<PlatformInputActionRequest> {
    let grounded = match action {
        ElementInputAction::Fill { .. } | ElementInputAction::Type { .. } => {
            ElementQueryResolver::resolve_editor(action.query(), snapshot)?
        }
        _ => ElementQueryResolver::resolve(action.query(), snapshot)?,
    };
    if let ElementInputAction::MultiTouch { gesture, .. } = action {
        // Same resolution as a tap; the fingers then go around the element's center.
        let center = element_center(&grounded, snapshot)?;
        return Ok(PlatformInputActionRequest {
            action_id: request.action_id.clone(),
            action: PlatformInputAction::Physical(PhysicalInputAction::MultiTouch(gesture.gesture(center))),
            grounding: Some(Box::new(grounded.grounding)),
            scrolls_past_screen_reader: false,
            deadline: request.deadline,
        });
    }
    let target = grounded.native_target;
    let application_id = application_id.to_owned();
    let grounded_action = match action {
        ElementInputAction::Tap { .. } => PlatformElementInputAction::Tap { application_id, target },
        ElementInputAction::DoubleTap { .. } => PlatformElementInputAction::DoubleTap { application_id, target },
        ElementInputAction::LongPress { duration, .. } => {
            PlatformElementInputAction::LongPress { application_id, target, duration: *duration }
        }
        ElementInputAction::Type { text, .. } => {
            PlatformElementInputAction::Type { application_id, target, text: text.clone() }
        }
        ElementInputAction::Fill { text, .. } => {
            PlatformElementInputAction::Fill { application_id, target, text: text.clone() }
        }
        ElementInputAction::MultiTouch { .. } => {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "A multi-touch element action was not grounded to a physical gesture.",
            ));
        }
    };
    Ok(PlatformInputActionRequest {
        action_id: request.action_id.clone(),
        action: PlatformInputAction::Element(grounded_action),
        grounding: Some(Box::new(grounded.grounding)),
        scrolls_past_screen_reader: false,
        deadline: request.deadline,
    })
}

/// The center of the resolved element's frame, normalized to the viewport. Resolution already
/// refused an off-screen element (`target_not_actionable`), so the clamp only absorbs the half
/// point of rounding slack the on-screen rule allows.
fn element_center(grounded: &ResolvedElementQuery, snapshot: &PerceptionSnapshot) -> TrailResult<NormalizedPoint> {
    let frame = &grounded.element.frame_in_screen_points;
    let viewport = &snapshot.geometry.viewport_in_screen_points;
    let has_size = viewport.width > 0.0 && viewport.height > 0.0;
    if !has_size {
        return Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The screen has no size yet."));
    }
    NormalizedPoint::new(
        ((frame.x + frame.width / 2.0 - viewport.x) / viewport.width).clamp(0.0, 1.0),
        ((frame.y + frame.height / 2.0 - viewport.y) / viewport.height).clamp(0.0, 1.0),
    )
}

/// The query, handed to the platform as written. The accessibility path resolves it against the
/// host's accessibility tree, which is a different tree from Perception's: grounding it here would
/// translate the query through a surface that does not answer it.
fn ungrounded_platform_request(
    request: &InputActionRequest,
    action: &ElementInputAction,
    application_id: &str,
) -> TrailResult<PlatformInputActionRequest> {
    let query = action.query();
    let target = ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: query.accessibility_identifier.clone(),
        label: query.label.clone().or_else(|| query.value.clone()),
        role: query.role,
        ordinal: query.index,
        ..ElementTargetSelectors::default()
    })?;
    let application_id = application_id.to_owned();
    let platform_action = match action {
        ElementInputAction::Tap { .. } => PlatformElementInputAction::Tap { application_id, target },
        ElementInputAction::DoubleTap { .. } => PlatformElementInputAction::DoubleTap { application_id, target },
        ElementInputAction::LongPress { duration, .. } => {
            PlatformElementInputAction::LongPress { application_id, target, duration: *duration }
        }
        ElementInputAction::Type { text, .. } => {
            PlatformElementInputAction::Type { application_id, target, text: text.clone() }
        }
        ElementInputAction::Fill { text, .. } => {
            PlatformElementInputAction::Fill { application_id, target, text: text.clone() }
        }
        ElementInputAction::MultiTouch { .. } => {
            // Multi-touch grounds in the Runtime, never here.
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "A multi-touch element action must be grounded in the Runtime.",
            ));
        }
    };
    Ok(PlatformInputActionRequest {
        action_id: request.action_id.clone(),
        action: PlatformInputAction::Element(platform_action),
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: request.deadline,
    })
}

/// A capture that reads the frontmost app's tree is that app's only if the application context
/// says it is in front. Another app or Home in front means the read was someone else's:
/// `application_not_foreground`, the same answer an app-scoped capture gives (and the one the
/// synchronization engine reads as "Home took the app away"). An unknown context cannot refute the
/// read; it goes ahead and the log says so.
pub(crate) async fn require_foreground_surface(
    application_id: &str,
    output: &dyn PerceptionOutputConnection,
    application_context: Option<&SessionApplicationContext>,
) -> TrailResult<()> {
    if output.perception_scope() != PerceptionScope::ForegroundSurface {
        return Ok(());
    }
    let Some(application_context) = application_context else {
        PERCEPTION_LOG.debug(
            "Foreground-scoped capture without an application context",
            &[("applicationId", LogValue::hash(application_id))],
        );
        return Ok(());
    };
    let mut context = application_context.snapshot();
    let refutes = match &context.surface {
        ApplicationSurface::Application(identifier) => identifier != application_id,
        ApplicationSurface::Home => context.home_application_id.as_deref() != Some(application_id),
        _ => false,
    };
    if refutes && application_context.confirm_foreground(application_id).await {
        // The cache trailed a relaunch made outside Trail; a fresh read has it.
        context = application_context.snapshot();
    }
    match &context.surface {
        ApplicationSurface::Application(identifier) if identifier == application_id => Ok(()),
        // Reading the Home screen itself (to open an app from it).
        ApplicationSurface::Home if context.home_application_id.as_deref() == Some(application_id) => Ok(()),
        ApplicationSurface::SystemUi { owner: Some(owner) } if owner == application_id => Ok(()),
        ApplicationSurface::Unknown | ApplicationSurface::SystemUi { owner: None } => {
            PERCEPTION_LOG.debug(
                "Application context cannot confirm the foreground",
                &[
                    ("applicationId", LogValue::hash(application_id)),
                    ("surface", LogValue::private(context.surface.diagnostic_value())),
                ],
            );
            Ok(())
        }
        surface => {
            let mut error = TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "The requested application is not in the foreground.",
            )
            .detail("expected", application_id)
            .detail("observed", surface.diagnostic_value());
            error.details.extend(surface.foreground_application_detail(Some(application_id)));
            Err(error)
        }
    }
}

/// Actions whose purpose is to take the target app out of the foreground.
fn expects_application_to_leave(action: &InputAction) -> bool {
    matches!(action, InputAction::Physical(PhysicalInputAction::Home | PhysicalInputAction::AppSwitcher))
}

fn make_visual_observation(
    sample: PlatformVisualSample,
    device_id: &DeviceId,
    token: &GenerationToken,
    mutation_sequence: u64,
) -> VisualObservation {
    VisualObservation::new(sample, device_id.clone(), token.session_id.clone(), token.ordinal, mutation_sequence)
}

/// Releases the visual observation when the read that opened it ends, however it ends.
fn cancel_on_drop(subscription: &Arc<dyn PlatformVisualObservationSubscription>) -> OnDrop<impl FnOnce()> {
    let subscription = subscription.clone();
    OnDrop::new(move || subscription.cancel())
}

/// Races one visual wait against the synchronization deadline. The deadline branch yields once
/// after waking so an already-available latest sample wins a tie, including under deterministic
/// clocks that advance directly to the deadline. `cancelled`, when given, ends the wait as
/// cancelled.
pub(crate) async fn latest_visual_sample(
    subscription: &dyn PlatformVisualObservationSubscription,
    deadline: u64,
    clock: &dyn RuntimeClock,
    cancelled: Option<&CancellationToken>,
) -> TrailResult<PlatformVisualSample> {
    let retired = async {
        match cancelled {
            Some(cancelled) => cancelled.cancelled().await,
            None => std::future::pending().await,
        }
    };
    let timed_out = async {
        clock.sleep_until(deadline).await;
        tokio::task::yield_now().await;
    };
    tokio::select! {
        biased;
        () = retired => Err(cancellation_error()),
        sample = subscription.latest() => sample,
        () = timed_out => Err(TrailError::new(
            TrailErrorCode::Timeout,
            "The visual observation exceeded the synchronization deadline.",
        )
        .retryable(true)),
    }
}

/// When the pre-dispatch visual baseline must have arrived: at most half of what is left of the
/// wait, because the settle that follows needs the rest. A device that cannot sample that fast is
/// better served by the semantic signal alone, or, with none beside it, by an action that fails
/// before anything is sent instead of one sent with no time left to settle.
fn visual_baseline_deadline(now: u64, deadline: u64) -> u64 {
    let remaining = deadline.saturating_sub(now);
    now + remaining / 2
}

/// The settle of an action whose generation retired under it: dispatched, its effect unobserved.
fn interrupted_synchronization(
    policy: &InputCompletionPolicy,
    semantic_baseline: Option<&PerceptionSnapshot>,
    visual_baseline: Option<&VisualObservation>,
    started_at: u64,
    finished_at: u64,
) -> SynchronizationResult {
    let mut result = SynchronizationResult::new(
        policy.mode,
        SynchronizationTerminal::Failed,
        SynchronizationTiming {
            first_change_nanoseconds: None,
            settle_nanoseconds: None,
            total_nanoseconds: duration(started_at, finished_at),
        },
    );
    result.signal = policy.signal;
    result.baseline = semantic_baseline.map(PerceptionSnapshot::reference);
    result.visual_baseline = visual_baseline.map(|observation| observation.reference.clone());
    result.failure_code = Some(TrailErrorCode::SessionStale);
    result
}

/// This failure, said to have happened before the action reached the device: the caller can repeat
/// the call without sending anything twice. Nothing was torn down either: only a sample that is
/// slow to arrive ran out of time.
fn before_dispatch(error: TrailError) -> TrailError {
    let mut undispatched =
        TrailError::new(error.code, "The screen could not be sampled in time, so nothing was sent to the device.")
            .retryable(true);
    undispatched.details = error.details;
    undispatched.causes = error.causes;
    undispatched.detail("reason", "action_not_dispatched")
}

/// Names the lock screen behind an `application_not_foreground`: the device is locked (or its
/// keyguard is up), which the person resolves, not Trail.
pub(crate) async fn naming_device_lock(error: TrailError, connection: &Arc<dyn DeviceSessionConnection>) -> TrailError {
    if error.code != TrailErrorCode::ApplicationNotForeground
        || error.details.iter().any(|detail| detail.key == "reason")
    {
        return error;
    }
    let Some(protected) = capability_of::<dyn ProtectedScreenConnection, _>(connection) else { return error };
    let screen = match protected.protected_screen().await {
        Ok(screen) => screen,
        Err(read_error) => {
            LOG.debug("device_lock_read_failed", &[("error", LogValue::error(&read_error))]);
            return error;
        }
    };
    let Some(screen) = screen.filter(|screen| screen.kind == ProtectedScreenKind::LockScreen) else { return error };
    let locked = !screen.is_swipe_lock();
    let message = if locked {
        "The device is locked, so the application is not in the foreground. Trail never unlocks the device; ask the user to unlock it."
    } else {
        "The keyguard is up (swipe up to continue, no credential asked), so the application is not in the foreground. Trail never unlocks the device; ask the user to swipe up."
    };
    let mut named = TrailError::new(error.code, message).retryable(error.retryable);
    named.details = error.details;
    named = named
        .detail("reason", if locked { "device_locked" } else { "keyguard_showing" })
        .detail("deviceLocked", if locked { "true" } else { "false" });
    if locked && let Some(credential) = screen.credential {
        named = named.detail("credential", credential.as_str());
    }
    named.causes = error.causes;
    named
}

/// Why `application_id` cannot be read now, `None` when it draws a screen.
pub(super) fn unreadable_application_error(
    application_id: &str,
    presence: &ApplicationPresenceSnapshot,
) -> Option<TrailError> {
    let (code, wire_presence, state) = match presence.presence {
        ApplicationPresence::Background => {
            (TrailErrorCode::ApplicationNotForeground, "background", "is in the background")
        }
        ApplicationPresence::NotRunning => (TrailErrorCode::ApplicationNotRunning, "not-running", "is not running"),
        _ => return None,
    };
    let mut error = TrailError::new(
        code,
        format!(
            "{application_id} {state}, so it draws no screen to read. Bring it to the front (launch or activate it), then read again."
        ),
    )
    .detail("applicationId", application_id)
    .detail("presence", wire_presence)
    .detail("presenceOrigin", presence.origin.as_str());
    if code == TrailErrorCode::ApplicationNotForeground {
        error.details.extend(presence.observed_surface.foreground_application_detail(Some(application_id)));
    }
    Some(error)
}
