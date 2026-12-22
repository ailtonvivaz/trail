//! What the holder of a Session lease operates through, and the handle that ends the lease.

use std::collections::HashSet;
use std::fmt;
use std::future::Future;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};

use serde::Serialize;
use trail_application::{
    ApplicationContextSnapshot, ApplicationContextSnapshotStream, ApplicationDetails, ApplicationExport, ApplicationIcon,
    ApplicationLaunchOptions, ApplicationList, ApplicationOperationReceipt,
};
use trail_base::{DeviceId, OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceLockState, DeviceRestoreKey, DeviceRestoreLifetime};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{
    ActionReceipt, ApplicationTarget, ConfirmableEffect, ConfirmationRequest, DeviceFrameSnapshot, InputAction,
    InputActionRequest, PerceptionRequest, PerceptionSnapshot, ScreenCapture, ScreenInfo, ScreenReaderExpectation,
    ScreenReaderExpectationExt, ScreenReaderState, ScreenReaderTouch, ScrollOutcome, SessionClaimKind,
    SessionMutationReceipt, SessionPingReceipt, SessionPingScope, SynchronizationResult, SynchronizationWaitRequest,
    VisualObservation,
};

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

    pub(crate) fn slot(&self) -> &Arc<SessionSlot> {
        &self.slot
    }

    pub(crate) fn lease(&self) -> &LeaseIdentity {
        &self.lease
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
    /// was confirmed earlier in this Session; a call with `confirmed == true` records it (`Session`
    /// scope only: an `EveryCall` effect is asked again next time).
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

    pub(crate) async fn operation_focus(&self, requested: Option<&str>, reading: bool) -> TrailResult<ApplicationFocus> {
        self.slot.operation_focus(requested, reading, &self.lease).await
    }

    /// Reads the screen of `requested`, or of the application in front when `None`, with the
    /// application's presence and the device's screen reader.
    pub async fn capture_perception_snapshot(&self, requested: Option<PerceptionRequest>) -> TrailResult<PerceptionSnapshot> {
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
            focus.check()?;
        }
        Ok(snapshot.reading(presence, reader))
    }

    pub async fn capture_visual_observation(&self) -> TrailResult<VisualObservation> {
        self.slot.capture_visual_observation(&self.lease).await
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
        let mut receipt = self.slot.perform_input(request, focus, reader.clone(), &self.lease).await?;
        receipt.scroll = scrolled;
        receipt.screen_reader = reader;
        Ok(receipt)
    }

    /// What an input action with `scroll_into_view` scrolls before it runs. `None` when the
    /// request did not ask for it.
    async fn scroll_into_view(
        &self,
        request: &InputActionRequest,
        focus: Option<&ApplicationFocus>,
    ) -> TrailResult<Option<ScrollOutcome>> {
        if !request.scroll_into_view || !matches!(request.action, InputAction::Element(_)) || focus.is_none() {
            return Ok(None);
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Scrolling an element into view is not available in this build.",
        )
        .detail("capability", "scrollIntoView"))
    }

    /// The device's screen reader (`None`: the platform has none).
    pub async fn screen_reader_state(&self) -> TrailResult<Option<ScreenReaderState>> {
        self.slot.screen_reader_state(&self.lease).await
    }

    /// The device's lock state; `None` when the platform reports none (the device never keeps a
    /// Session from its capabilities behind a lock screen).
    pub async fn device_lock_state(&self) -> TrailResult<Option<DeviceLockState>> {
        self.slot.device_lock_state(&self.lease).await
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

    /// Waits until the screen changes or settles (`request.policy`), or until an element reaches
    /// its condition (`request.element`).
    pub async fn wait_for_synchronization(&self, request: &SynchronizationWaitRequest) -> TrailResult<SynchronizationResult> {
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

    pub async fn terminate_application(&self, application_id: Option<&str>) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.terminate_application(application_id, &self.lease).await
    }

    pub async fn reset_application(&self, application_id: Option<&str>) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.reset_application(application_id, &self.lease).await
    }

    pub async fn clear_application_data(&self, application_id: Option<&str>) -> TrailResult<ApplicationOperationReceipt> {
        self.slot.clear_application_data(application_id, &self.lease).await
    }

    pub async fn application_details(
        &self,
        application_id: Option<&str>,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.slot.application_details(application_id, include_data_size, &self.lease).await
    }

    pub async fn export_application(&self, application_id: Option<&str>, directory: &Path) -> TrailResult<ApplicationExport> {
        self.slot.export_application(application_id, directory, &self.lease).await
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
        Self { slot, lease: grant.identity, on_close: Mutex::new(on_close), is_closed: AtomicBool::new(false), access: grant.access }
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
