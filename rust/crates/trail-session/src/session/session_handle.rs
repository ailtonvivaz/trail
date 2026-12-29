//! What the holder of a Session lease operates through, and the handle that ends the lease.

use std::collections::HashSet;
use std::fmt;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use serde::Serialize;
use trail_application::{
    ApplicationContextSnapshot, ApplicationContextSnapshotStream, ApplicationDetails, ApplicationExport,
    ApplicationIcon, ApplicationLaunchOptions, ApplicationList, ApplicationOperationReceipt,
};
use trail_base::{DeviceId, EventStream, OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldObservation, DeviceFoldReceipt, DeviceLockState,
    DeviceRestoreKey, DeviceRestoreLifetime, DeviceRotationLockObservation, ProtectedScreenObservation,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, ConfirmableEffect, ConfirmationRequest, DeviceFrameSnapshot,
    DevicePhysicalOrientation, HardwareButton, HardwareButtonPhase, InputAction, InputActionRequest,
    InteractivePointerEvent, PerceptionRequest, PerceptionSnapshot, ScreenCapture, ScreenInfo, ScreenReaderExpectation,
    ScreenReaderExpectationExt, ScreenReaderState, ScreenReaderTouch, ScreenVideo, ScreenVideoContinuation,
    ScreenVideoRequest, SessionClaimKind, SessionMutationReceipt, SessionPingReceipt, SessionPingScope,
    SynchronizationResult, SynchronizationWaitRequest, VisualObservation,
};

use trail_stream::ScreenStream;

use super::application_focus::ApplicationFocus;
use super::session_slot::{DeferredClose, LeaseGrant, LeaseIdentity, SessionSlot};

static LOG: Logger = Logger::new(Area::Runtime, "session");

/// One lease's way to the device. Every call is fenced by the lease: after the lease is released
/// or its generation retired, calls fail `session_stale`.
#[derive(Clone)]
pub struct DeviceSessionAccess {
    slot: Arc<SessionSlot>,
    lease: LeaseIdentity,
}

impl fmt::Debug for DeviceSessionAccess {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DeviceSessionAccess")
            .field("device_id", &self.lease.token.device_id)
            .field("session_id", &self.lease.token.session_id)
            .field("generation", &self.lease.token.ordinal)
            .field("lease_id", &self.lease.lease_id)
            .finish()
    }
}

impl DeviceSessionAccess {
    pub(crate) fn new(slot: Arc<SessionSlot>, lease: LeaseIdentity) -> Self {
        Self { slot, lease }
    }

    pub fn device_id(&self) -> &DeviceId {
        &self.lease.token.device_id
    }

    pub fn session_id(&self) -> &str {
        &self.lease.token.session_id
    }

    pub fn generation(&self) -> u64 {
        self.lease.token.ordinal
    }

    /// The boot this generation runs on now (a restart inside the Session changes it).
    pub fn boot_identity(&self) -> String {
        self.slot.current_boot_identity(&self.lease.token)
    }

    /// Fails `confirmation_required` unless `confirmed` is true or (scope `Session`) the effect
    /// was confirmed earlier in this Session, on the same subject; a call with `confirmed == true`
    /// records it (`Session` scope only: an `EveryCall` effect is asked again next time).
    pub fn require_confirmation(&self, request: &ConfirmationRequest, confirmed: bool) -> TrailResult<()> {
        self.slot.require_confirmation(request, confirmed, &self.lease)
    }

    /// Effects confirmed in this Session (diagnostic, `session probe`).
    pub fn confirmed_effects(&self) -> HashSet<ConfirmableEffect> {
        self.slot.confirmed_effects(&self.lease)
    }

    /// Writes what the device has now, BEFORE Trail changes it. The first original of a key is
    /// kept. A write error aborts the change: no ledger entry, no change. The connection must
    /// offer `DeviceRestoring`, or the entry could never be undone.
    pub fn record_restore<V: Serialize>(
        &self,
        key: DeviceRestoreKey,
        original: &V,
        lifetime: DeviceRestoreLifetime,
    ) -> TrailResult<()> {
        let data = serde_json::to_vec(original).map_err(|_| {
            TrailError::new(TrailErrorCode::Internal, "The value to restore could not be encoded; nothing was changed.")
        })?;
        self.slot.record_restore(key, data, lifetime, &self.lease)
    }

    /// The provider undid the change itself (the person asked to stop the simulation): the entry
    /// goes.
    pub fn forget_restore(&self, key: &DeviceRestoreKey) -> TrailResult<()> {
        self.slot.forget_restore(key, &self.lease)
    }

    /// Retires this lease's generation, after the mutation it runs when it runs one.
    pub fn invalidate_session(&self, reason: TrailError) {
        self.slot.invalidate_lease(reason, &self.lease);
    }

    pub async fn ping(&self) -> TrailResult<SessionPingReceipt> {
        self.slot.ping(&self.lease, SessionPingScope::Functional).await
    }

    /// Liveness for long holds such as the screen stream: never starts an on-demand Runner.
    pub async fn confirm_lease_readiness(&self) -> TrailResult<SessionPingReceipt> {
        self.slot.ping(&self.lease, SessionPingScope::Lease).await
    }

    pub async fn screen_geometry(&self) -> TrailResult<ScreenInfo> {
        self.slot.screen_geometry(&self.lease).await
    }

    pub async fn capture_screenshot(&self) -> TrailResult<ScreenCapture> {
        self.slot.capture_screenshot(&self.lease).await
    }

    pub async fn resolve_device_frame(&self) -> TrailResult<Option<DeviceFrameSnapshot>> {
        self.slot.resolve_device_frame(&self.lease).await
    }

    pub(crate) async fn operation_focus(
        &self,
        requested: Option<&str>,
        reading: bool,
    ) -> TrailResult<ApplicationFocus> {
        self.slot.operation_focus(requested, reading, &self.lease).await
    }

    /// Reads the screen of `requested`, or of the application in front when `None`, with the
    /// application's presence and the device's screen reader.
    pub async fn capture_perception_snapshot(
        &self,
        requested: Option<PerceptionRequest>,
    ) -> TrailResult<PerceptionSnapshot> {
        let (focus, request) = match requested {
            Some(requested) => (None, requested),
            None => {
                let current = self.operation_focus(None, true).await?;
                let request = PerceptionRequest::new(current.identifier.as_str())?;
                (Some(current), request)
            }
        };
        let presence = self.slot.require_readable_application(&request.application_id, &self.lease).await?;
        let snapshot = self.slot.capture_perception_snapshot(&request, &self.lease).await?;
        let reader = self.screen_reader_for_action(None).await?;
        if let Some(focus) = &focus {
            focus.confirm().await?;
        }
        Ok(snapshot.reading(presence, reader))
    }

    pub async fn capture_visual_observation(&self) -> TrailResult<VisualObservation> {
        self.slot.capture_visual_observation(&self.lease).await
    }

    /// One swipe of a scroll, in order with every other change of this device. The scroll checked
    /// the reader itself and keeps its focus.
    pub(crate) async fn perform_scroll_swipe(
        &self,
        request: InputActionRequest,
        focus: &ApplicationFocus,
        before: Arc<PerceptionSnapshot>,
    ) -> TrailResult<ActionReceipt> {
        self.slot.perform_input(request, Some(focus.clone()), None, Some(before), &self.lease).await
    }

    /// Runs one input action in order with every other change of this device and, unless its
    /// completion is `dispatch`, waits for what it did to the screen.
    pub async fn perform_input(&self, request: InputActionRequest) -> TrailResult<ActionReceipt> {
        let reader = self.screen_reader_for_action(request.expect_screen_reader).await?;
        let request = ScreenReaderTouch::reader_request(request, reader.as_ref())?;
        let focus = match &request.action {
            InputAction::Element(action) => {
                let requested = match action.application() {
                    ApplicationTarget::Foreground => request.completion.application_id.clone(),
                    ApplicationTarget::Identifier(identifier) => Some(identifier.clone()),
                };
                let focus = self.operation_focus(requested.as_deref(), false).await?;
                self.validate_reference(Some(action.query()), &focus.identifier)?;
                Some(focus)
            }
            InputAction::Physical(_) => None,
        };
        let scrolled = self.scroll_into_view(&request, focus.as_ref()).await?;
        let mut receipt = self.slot.perform_input(request, focus, reader.clone(), None, &self.lease).await?;
        receipt.scroll = scrolled;
        receipt.screen_reader = reader;
        Ok(receipt)
    }

    /// The device's screen reader (`None`: the platform has none).
    pub async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        self.slot.screen_reader_state(&self.lease).await
    }

    /// One frame of a live pointer (a mirror's finger), in order with every other change.
    pub async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        self.slot.perform_interactive_pointer(event, &self.lease).await
    }

    /// One edge of a hardware button a person holds live, in order with every other change.
    pub async fn perform_hardware_button(&self, button: HardwareButton, phase: HardwareButtonPhase) -> TrailResult<()> {
        self.slot.perform_hardware_button(button, phase, &self.lease).await
    }

    /// The device's lock state; `None` when the platform reports none (the device never keeps a
    /// Session from its capabilities behind a lock screen).
    pub async fn device_lock_state(&self) -> TrailResult<Option<DeviceLockState>> {
        self.slot.device_lock_state(&self.lease).await
    }

    /// The protected screen (Android `FLAG_SECURE`) the guest shows now; its capture is black.
    /// `protected_screen` is `None` when nothing is protected or the platform has no such screens.
    pub async fn protected_screen(&self) -> TrailResult<ProtectedScreenObservation> {
        self.slot.protected_screen(&self.lease).await
    }

    /// The fold of a multi-panel device; `capability_unavailable` on a single-panel device.
    pub async fn fold_state(&self) -> TrailResult<DeviceFoldObservation> {
        self.slot.fold_state(&self.lease).await
    }

    /// Reads the reader before an action: checks the action's expectation and returns the state
    /// for the receipt. Without an expectation a failed read only drops the field.
    pub(crate) async fn screen_reader_for_action(
        &self,
        expectation: Option<ScreenReaderExpectation>,
    ) -> TrailResult<Option<ScreenReaderState>> {
        let Some(expectation) = expectation else {
            return match self.slot.screen_reader_state(&self.lease).await {
                Ok(state) => Ok(state),
                Err(error) if error.code != TrailErrorCode::SessionStale => {
                    LOG.debug("screen_reader_state_read_failed", &[("error", LogValue::error(&error))]);
                    Ok(None)
                }
                Err(error) => Err(error),
            };
        };
        let state = self.slot.screen_reader_state(&self.lease).await?;
        expectation.check(state.as_ref())?;
        Ok(state)
    }

    /// "The fold may have changed" while the stream is consumed; borrows this lease, so the caller
    /// keeps it open meanwhile. `capability_unavailable` without a fold or a signal.
    pub async fn observe_fold_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_fold_changes(&self.lease).await
    }

    /// "What is on screen may have changed" while the stream is consumed; borrows this lease, so
    /// the caller keeps it open meanwhile. `capability_unavailable` without such a signal.
    pub async fn observe_screen_content_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_screen_content_changes(&self.lease).await
    }

    /// "The device's lock state may have changed" while the stream is consumed; borrows this
    /// lease. `capability_unavailable` without such a signal.
    pub async fn observe_device_lock_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_device_lock_changes(&self.lease).await
    }

    /// "The screen geometry may have changed" (a turn, a fold, a resize) while the stream is
    /// consumed; borrows this lease. `capability_unavailable` without such a signal.
    pub async fn observe_screen_geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_screen_geometry_changes(&self.lease).await
    }

    /// "A runtime permission may have changed" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    pub async fn observe_runtime_permission_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_runtime_permission_changes(&self.lease).await
    }

    /// "An application may have been installed, updated or removed" while the stream is consumed;
    /// borrows this lease. `capability_unavailable` without such a signal.
    pub async fn observe_application_inventory_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_application_inventory_changes(&self.lease).await
    }

    /// "Language, region, time zone or time may have changed" while the stream is consumed;
    /// borrows this lease. `capability_unavailable` without such a signal.
    pub async fn observe_regional_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_regional_settings_changes(&self.lease).await
    }

    /// "An accessibility, display or screen reader setting may have changed" while the stream is
    /// consumed; borrows this lease. `capability_unavailable` without such a signal.
    pub async fn observe_system_settings_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_system_settings_changes(&self.lease).await
    }

    /// "The screen reader said something" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    pub async fn observe_screen_reader_speech_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_screen_reader_speech_changes(&self.lease).await
    }

    /// "The device's location fix may have moved" while the stream is consumed; borrows this
    /// lease. `capability_unavailable` without such a signal.
    pub async fn observe_device_location_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_device_location_changes(&self.lease).await
    }

    /// "The rotation lock may have changed" while the stream is consumed; borrows this lease.
    /// `capability_unavailable` without such a signal.
    pub async fn observe_rotation_lock_changes(&self) -> TrailResult<EventStream<()>> {
        self.slot.observe_rotation_lock_changes(&self.lease).await
    }

    /// Explicit fold change (posture, pose or hinge angle). Never performed implicitly.
    pub async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldReceipt> {
        self.slot.change_fold(request, &self.lease).await
    }

    /// Holds the device in `orientation` (any device, foldable or not); returns once applied.
    pub async fn set_device_orientation(
        &self,
        orientation: DevicePhysicalOrientation,
    ) -> TrailResult<SessionMutationReceipt> {
        self.slot.set_device_orientation(orientation, &self.lease).await
    }

    /// The device's own rotation lock ("rotate automatically"); `capability_unavailable` on a
    /// device without one (simulators, emulators and iOS devices turn through
    /// `set_device_orientation`).
    pub async fn rotation_lock(&self) -> TrailResult<DeviceRotationLockObservation> {
        self.slot.rotation_lock(&self.lease).await
    }

    /// Turns the device's rotation automatic or locks it at its current turn, ordered with every
    /// other mutation; returns once the device took it. `capability_unavailable` without a lock.
    pub async fn set_rotation_automatic(&self, automatic: bool) -> TrailResult<SessionMutationReceipt> {
        self.slot.set_rotation_automatic(automatic, &self.lease).await
    }

    /// Continuous hinge drive for live controls; returns once applied.
    pub async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<SessionMutationReceipt> {
        self.slot.drive_fold(drive, &self.lease).await
    }

    /// Waits until the screen changes or settles (`request.policy`), or until an element reaches
    /// its condition (`request.element`).
    pub async fn wait_for_synchronization(
        &self,
        request: &SynchronizationWaitRequest,
    ) -> TrailResult<SynchronizationResult> {
        if let Some(condition) = &request.element {
            let focus = self.operation_focus(request.application_id.as_deref(), false).await?;
            self.validate_reference(Some(&condition.query), &focus.identifier)?;
            return self.wait_for_element(request, condition, &focus).await;
        }
        self.slot.wait_for_synchronization(request, &self.lease).await
    }

    /// The Session's clock, for operations built on this access that share its time base.
    pub fn runtime_clock(&self) -> SharedClock {
        self.slot.runtime_clock()
    }

    pub async fn open_screen_stream(&self) -> TrailResult<ScreenStream> {
        self.slot.open_screen_stream(&self.lease).await
    }

    /// Records the screen into `directory`, an empty folder the video owns, until stopped.
    /// `sound`: the effective request (setting and per-recording override already resolved).
    /// `continuing`: the video to go on with, from the termination of a recording on an earlier
    /// Session.
    pub async fn start_screen_video(
        &self,
        directory: impl Into<PathBuf>,
        sound: bool,
        continuing: Option<Arc<dyn ScreenVideoContinuation>>,
    ) -> TrailResult<ScreenVideo> {
        let mut request = ScreenVideoRequest::new(directory, sound);
        request.continuing = continuing;
        self.slot.start_screen_video(request, &self.lease).await
    }

    pub async fn list_applications(&self) -> TrailResult<ApplicationList> {
        self.slot.list_applications(&self.lease).await
    }

    pub async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        self.slot.application_icon(application_id, &self.lease).await
    }

    pub fn application_context_snapshot(&self) -> TrailResult<ApplicationContextSnapshot> {
        self.slot.application_context_snapshot(&self.lease)
    }

    /// Observes the application context reduced by this exact Session generation. This borrows
    /// the existing lease and never opens another device observer or owner.
    pub fn observe_application_context(&self) -> TrailResult<ApplicationContextSnapshotStream> {
        self.slot.observe_application_context(&self.lease)
    }

    pub async fn select_application(&self, application_id: &str) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.select_application(application_id, &self.lease).await
    }

    pub async fn install_application(&self, bundle: &Path) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.install_application(bundle, &self.lease).await
    }

    pub async fn uninstall_application(&self, application_id: &str) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.uninstall_application(application_id, &self.lease).await
    }

    /// Launches `application_id`, or the selected application when `None`.
    pub async fn launch_application(
        &self,
        application_id: Option<&str>,
        options: ApplicationLaunchOptions,
    ) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.launch_application(application_id, options, &self.lease).await
    }

    pub async fn activate_application(&self, application_id: Option<&str>) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.activate_application(application_id, &self.lease).await
    }

    pub async fn terminate_application(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.terminate_application(application_id, &self.lease).await
    }

    pub async fn reset_application(&self, application_id: Option<&str>) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.reset_application(application_id, &self.lease).await
    }

    pub async fn clear_application_data(
        &self,
        application_id: Option<&str>,
    ) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.clear_application_data(application_id, &self.lease).await
    }

    pub async fn application_details(
        &self,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.slot.application_details(application_id, include_data_size, &self.lease).await
    }

    pub async fn export_application(
        &self,
        application_id: Option<&str>,
        directory: &Path,
    ) -> TrailResult<ApplicationExport> {
        self.slot.export_application(application_id, directory, &self.lease).await
    }

    pub async fn perform_notification(
        &self,
        operation: trail_application::NotificationOperation,
    ) -> TrailResult<Option<bool>> {
        self.slot.perform_notification(operation, &self.lease).await
    }

    pub async fn open_url(&self, url: &str) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.open_application_url(url, &self.lease).await
    }

    /// Runs `operation` in order with every other change of this device and returns its receipt.
    /// It runs once and to its end in a task the Session owns, even when this caller stops waiting.
    /// `changes_device == false` for a mutation that leaves the device as it was (a capture saved
    /// to disk), which a running Scenario does not block.
    pub async fn perform_ordered_mutation<F, Fut>(
        &self,
        label: &str,
        changes_device: bool,
        operation: F,
    ) -> TrailResult<SessionMutationReceipt>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = TrailResult<()>> + Send + 'static,
    {
        self.slot.perform_ordered_mutation(&self.lease, label, changes_device, operation).await
    }

    /// Whether the platform connection of this generation offers the trait `C`.
    pub(crate) fn offers_platform_connection<C: ?Sized + 'static>(&self) -> TrailResult<bool> {
        self.slot.offers_platform_connection::<C>(&self.lease)
    }

    /// Runs `body` on the platform connection of this generation as the trait `C` (written
    /// `dyn Trait`): `capability_unavailable` when the connection does not offer it. A failure
    /// that means the generation is lost retires it.
    pub async fn with_platform_connection<C, T, F, Fut>(&self, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        self.slot.with_platform_connection::<C, T, F, Fut>(&self.lease, body).await
    }
}

type OnClose = Box<dyn FnOnce() + Send>;

/// A lease on a device's Session. `close` ends it; a handle dropped without `close` (its caller
/// went away) ends it once the change it runs, if any, ended, as its caller would have closed it
/// after hearing the outcome.
pub struct SessionHandle {
    slot: Arc<SessionSlot>,
    lease: LeaseIdentity,
    on_close: Mutex<Option<OnClose>>,
    is_closed: AtomicBool,
    access: DeviceSessionAccess,
}

impl fmt::Debug for SessionHandle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SessionHandle")
            .field("lease_id", &self.lease.lease_id)
            .field("closed", &self.is_closed.load(Ordering::Acquire))
            .finish_non_exhaustive()
    }
}

impl SessionHandle {
    pub(crate) fn new(slot: Arc<SessionSlot>, grant: LeaseGrant, on_close: Option<OnClose>) -> Self {
        Self {
            slot,
            lease: grant.identity,
            on_close: Mutex::new(on_close),
            is_closed: AtomicBool::new(false),
            access: grant.access,
        }
    }

    pub fn access(&self) -> &DeviceSessionAccess {
        &self.access
    }

    /// Ends the lease. Idempotent.
    pub fn close(&self) {
        if self.is_closed.swap(true, Ordering::AcqRel) {
            return;
        }
        self.slot.release(&self.lease);
        let on_close = self.on_close.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(on_close) = on_close {
            on_close();
        }
    }

    /// Runs `operation` holding the claim `kind` on this Session, released when the operation
    /// ends or its caller goes away.
    pub async fn with_claim<T, F, Fut>(&self, kind: SessionClaimKind, operation: F) -> TrailResult<T>
    where
        F: FnOnce(DeviceSessionAccess) -> Fut,
        Fut: Future<Output = TrailResult<T>>,
    {
        let claim_id = self.acquire_claim(kind)?;
        let slot = self.slot.clone();
        let lease = self.lease.clone();
        let _release = OnDrop::new(move || slot.release_claim(&claim_id, &lease));
        operation(self.access.clone()).await
    }

    /// Whether the generation this handle leases was retired under it.
    pub fn generation_ended(&self) -> bool {
        !self.slot.generation_is_live(&self.lease)
    }

    pub fn mark_finite_operation(&self) {
        self.slot.mark_finite_operation(&self.lease);
    }

    pub fn acquire_claim(&self, kind: SessionClaimKind) -> TrailResult<String> {
        if self.is_closed.load(Ordering::Acquire) {
            return Err(TrailError::new(TrailErrorCode::SessionStale, "The Session handle is already closed."));
        }
        self.slot.acquire_claim(kind, &self.lease)
    }

    pub fn release_claim(&self, claim_id: &str) {
        self.slot.release_claim(claim_id, &self.lease);
    }
}

impl Drop for SessionHandle {
    fn drop(&mut self) {
        if self.is_closed.swap(true, Ordering::AcqRel) {
            return;
        }
        let slot = self.slot.clone();
        let lease = self.lease.clone();
        let on_close = self.on_close.get_mut().unwrap_or_else(PoisonError::into_inner).take();
        let close: DeferredClose = Box::new(move || {
            slot.release(&lease);
            if let Some(on_close) = on_close {
                on_close();
            }
        });
        if let Some(close) = self.slot.defer_close_until_mutation_ends(&self.lease, close) {
            close();
        }
    }
}
