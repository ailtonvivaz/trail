//! A Session adapter that lives in memory: devices a test lists, stages it can hold at a barrier or
//! fail, and connections whose capabilities follow the fixtures it was given.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDeleteResult, DeviceDescriptor, DeviceDiscoveryProvider, DeviceFoldChangeRequest, DeviceFoldConnection,
    DeviceFoldDrive, DeviceFoldState, DeviceObservedState, DeviceOrientationConnection,
    DeviceRestartInSessionConnection, DeviceRestartResult, DeviceStartResult, DeviceStopResult,
};
use trail_runtime::{
    CleanupFailure, DevicePhysicalOrientation, DeviceSessionConnection, ElementGrounding, GenerationToken, InputAction,
    InputActionKind, InputConnection, InteractivePointerEvent, PerceptionOutputConnection, PerceptionRequest,
    PlatformActionResult, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
    PlatformPerceptionObservation, PlatformScreenVideoRecording, PlatformScreenshot,
    PlatformVisualObservationSubscription, PlatformVisualSample, RuntimeShutdownPreparingConnection, ScreenGeometry,
    ScreenOutputConnection, ScreenReaderState, ScreenReaderStateConnection, ScreenVideoConnection, ScreenVideoRequest,
    SessionReadiness, SessionSetupFailure, SessionTeardownReport, VisualOutputConnection,
};
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};

use super::fake_screen_video_device::FakeScreenVideoDevice;
use super::fake_stage_barrier::FakeStageBarrier;
use crate::{RuntimePolicy, SessionAdapter};

/// A stage of the fake's work a test can hold at a barrier or fail.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FakeSessionStage {
    Discovery,
    Resolve,
    Start,
    Stop,
    Create,
    Ping,
    Screen,
    Screenshot,
    Perception,
    Input,
    Stream,
    Visual,
    PrepareDevice,
    PrepareShutdown,
    Shutdown,
    ShutdownComplete,
    Recover,
    AdapterShutdown,
}

/// What the fake's screen shows and how it is read.
#[derive(Clone)]
pub struct FakeOutputFixture {
    pub screen: ScreenGeometry,
    pub screenshot: PlatformScreenshot,
    pub perception_by_application_id: HashMap<String, PlatformPerceptionObservation>,
    pub screen_stream_subscription: Option<Arc<dyn PlatformScreenStreamSubscription>>,
    /// The samples of the fake's pixels; `None` is a device that samples none (a physical iPhone).
    pub visual_observation_subscription: Option<Arc<dyn PlatformVisualObservationSubscription>>,
    /// What records the fake's screen; `None` is a device whose screen cannot be recorded.
    pub screen_video: Option<Arc<FakeScreenVideoDevice>>,
}

impl FakeOutputFixture {
    pub fn new(
        screen: ScreenGeometry,
        screenshot: PlatformScreenshot,
        perception_by_application_id: HashMap<String, PlatformPerceptionObservation>,
    ) -> Self {
        Self {
            screen,
            screenshot,
            perception_by_application_id,
            screen_stream_subscription: None,
            visual_observation_subscription: None,
            screen_video: None,
        }
    }
}

type InputOperation = Arc<dyn Fn(&PlatformInputAction) -> TrailResult<PlatformActionResult> + Send + Sync>;
type PointerOperation = Arc<dyn Fn(&InteractivePointerEvent) -> TrailResult<()> + Send + Sync>;

/// What the fake's input does with each action.
#[derive(Clone)]
pub struct FakeInputFixture {
    pub element_grounding: ElementGrounding,
    operation: InputOperation,
    interactive_pointer_operation: PointerOperation,
    /// The device's screen reader as the fake reports it (`None`: no reader).
    pub screen_reader: Option<ScreenReaderState>,
}

impl FakeInputFixture {
    /// Every action succeeds with `result`.
    pub fn with_result(result: PlatformActionResult) -> Self {
        Self::with_operation(move |_| Ok(result.clone()))
    }

    pub fn with_operation(
        operation: impl Fn(&PlatformInputAction) -> TrailResult<PlatformActionResult> + Send + Sync + 'static,
    ) -> Self {
        Self {
            element_grounding: ElementGrounding::Platform,
            operation: Arc::new(operation),
            interactive_pointer_operation: Arc::new(|_| Ok(())),
            screen_reader: None,
        }
    }

    pub fn with_interactive_pointer(
        mut self,
        operation: impl Fn(&InteractivePointerEvent) -> TrailResult<()> + Send + Sync + 'static,
    ) -> Self {
        self.interactive_pointer_operation = Arc::new(operation);
        self
    }

    fn perform(&self, action: &PlatformInputAction) -> TrailResult<PlatformActionResult> {
        (self.operation)(action)
    }

    fn perform_interactive_pointer(&self, event: &InteractivePointerEvent) -> TrailResult<()> {
        (self.interactive_pointer_operation)(event)
    }
}

type FoldChange = Box<dyn Fn(&DeviceFoldChangeRequest, &DeviceFoldState) -> TrailResult<DeviceFoldState> + Send + Sync>;

/// A foldable device: reads return the current state; a change applies `change` to it.
pub struct FakeFoldFixture {
    current: Mutex<DeviceFoldState>,
    driven: Mutex<Vec<DeviceFoldDrive>>,
    turned: Mutex<Vec<DevicePhysicalOrientation>>,
    late_arrival: Mutex<Option<DeviceFoldState>>,
    change: FoldChange,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

impl FakeFoldFixture {
    pub fn new(
        initial: DeviceFoldState,
        change: impl Fn(&DeviceFoldChangeRequest, &DeviceFoldState) -> TrailResult<DeviceFoldState> + Send + Sync + 'static,
    ) -> Self {
        Self {
            current: Mutex::new(initial),
            driven: Mutex::new(Vec::new()),
            turned: Mutex::new(Vec::new()),
            late_arrival: Mutex::new(None),
            change: Box::new(change),
        }
    }

    fn state(&self) -> DeviceFoldState {
        locked(&self.current).clone()
    }

    /// Every continuous drive applied, in order.
    pub fn drives(&self) -> Vec<DeviceFoldDrive> {
        locked(&self.driven).clone()
    }

    fn drive(&self, drive: DeviceFoldDrive) {
        locked(&self.driven).push(drive);
    }

    /// Every turn applied, in order.
    pub fn turns(&self) -> Vec<DevicePhysicalOrientation> {
        locked(&self.turned).clone()
    }

    fn turn(&self, orientation: DevicePhysicalOrientation) {
        locked(&self.turned).push(orientation);
    }

    /// A state the device reaches only after a change gives up (its panel lights late): a change
    /// that fails leaves the device here, so the reads after the failure find it.
    pub fn lights_late(&self, state: DeviceFoldState) {
        *locked(&self.late_arrival) = Some(state);
    }

    fn apply(&self, request: &DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        let mut current = locked(&self.current);
        match (self.change)(request, &current) {
            Ok(changed) => {
                *current = changed.clone();
                Ok(changed)
            }
            Err(error) => {
                if let Some(late) = locked(&self.late_arrival).clone() {
                    *current = late;
                }
                Err(error)
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FakeRuntimeEvent {
    pub sequence: u64,
    pub stage: FakeSessionStage,
    pub device_id: Option<DeviceId>,
    pub session_id: Option<String>,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct FakeStageFault {
    pub error: TrailError,
    pub resource_absence_proven: bool,
    /// The next pass through the stage works again.
    pub once: bool,
}

impl FakeStageFault {
    pub fn new(error: TrailError) -> Self {
        Self { error, resource_absence_proven: true, once: false }
    }

    pub fn once(error: TrailError) -> Self {
        Self { once: true, ..Self::new(error) }
    }

    pub fn unproven(error: TrailError) -> Self {
        Self { resource_absence_proven: false, ..Self::new(error) }
    }
}

/// Deterministic resources created by the fake adapter's transactional setup. They model ownership
/// and rollback order only.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FakeSessionSetupResource {
    ArtifactReservation,
    RunnerProcess,
    PrivateTransport,
}

impl FakeSessionSetupResource {
    pub const ALL: [Self; 3] = [Self::ArtifactReservation, Self::RunnerProcess, Self::PrivateTransport];
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum FakeSessionSetupJournalAction {
    Started,
    RolledBack,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FakeSessionSetupJournalEntry {
    pub sequence: u64,
    pub device_id: DeviceId,
    pub session_id: String,
    pub resource: FakeSessionSetupResource,
    pub action: FakeSessionSetupJournalAction,
}

/// Resources explicitly created and retained by `FakeSessionAdapter` and its barriers. The fake
/// owns no tasks, timers, child processes or file descriptors, so those counts are structurally
/// zero.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct FakeAdapterResourceLedger {
    pub active_connections: usize,
    pub pending_barrier_continuations: usize,
    pub pending_barrier_observers: usize,
    pub owned_tasks: usize,
    pub owned_timers: usize,
    pub owned_child_processes: usize,
    pub owned_file_descriptors: usize,
}

impl FakeAdapterResourceLedger {
    pub fn is_empty(&self) -> bool {
        self.active_connections == 0
            && self.pending_barrier_continuations == 0
            && self.pending_barrier_observers == 0
            && self.owned_tasks == 0
            && self.owned_timers == 0
            && self.owned_child_processes == 0
            && self.owned_file_descriptors == 0
    }
}

struct FakeAdapterState {
    devices: Vec<DeviceDescriptor>,
    output_fixture: Option<FakeOutputFixture>,
    input_fixture: Option<FakeInputFixture>,
    screenshots: VecDeque<PlatformScreenshot>,
    perception_sequences: HashMap<String, Vec<PlatformPerceptionObservation>>,
    perception_sequence_indices: HashMap<String, usize>,
    events: Vec<FakeRuntimeEvent>,
    faults: HashMap<FakeSessionStage, FakeStageFault>,
    setup_faults: HashMap<FakeSessionSetupResource, FakeStageFault>,
    barriers: HashMap<FakeSessionStage, Arc<FakeStageBarrier>>,
    active_sessions: HashMap<String, GenerationToken>,
    setup_tokens: HashMap<String, GenerationToken>,
    active_setup_resources: HashMap<String, Vec<FakeSessionSetupResource>>,
    setup_journal: Vec<FakeSessionSetupJournalEntry>,
    sequence: u64,
    teardown_absence_proven: bool,
    recovery_absence_proven: bool,
    live_power_states: HashMap<DeviceId, DeviceObservedState>,
    preferred_routes: HashSet<DeviceId>,
    restarts_in_session: bool,
    in_session_restarts: Vec<String>,
    deleted_device_ids: Vec<DeviceId>,
}

impl FakeAdapterState {
    fn barrier(&mut self, stage: FakeSessionStage) -> Arc<FakeStageBarrier> {
        self.barriers.entry(stage).or_default().clone()
    }

    fn record(
        &mut self,
        stage: FakeSessionStage,
        device_id: Option<&DeviceId>,
        session_id: Option<&str>,
        detail: String,
    ) {
        self.sequence = self.sequence.wrapping_add(1);
        self.events.push(FakeRuntimeEvent {
            sequence: self.sequence,
            stage,
            device_id: device_id.cloned(),
            session_id: session_id.map(str::to_owned),
            detail,
        });
    }

    fn device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.devices.iter().find(|device| device.device_id == *device_id).cloned().ok_or_else(|| not_found(device_id))
    }

    fn replace(&mut self, device: DeviceDescriptor) {
        for existing in &mut self.devices {
            if existing.device_id == device.device_id {
                *existing = device.clone();
            }
        }
    }

    fn next_perception(
        &mut self,
        application_id: &str,
        fallback: Option<&PlatformPerceptionObservation>,
    ) -> Option<PlatformPerceptionObservation> {
        let Some(sequence) = self.perception_sequences.get(application_id).filter(|sequence| !sequence.is_empty())
        else {
            return fallback.cloned();
        };
        let index = self.perception_sequence_indices.get(application_id).copied().unwrap_or(0);
        let observation = sequence[index.min(sequence.len() - 1)].clone();
        self.perception_sequence_indices.insert(application_id.to_owned(), index + 1);
        Some(observation)
    }

    fn activate(&mut self, token: &GenerationToken) -> bool {
        if self.active_sessions.contains_key(&token.session_id)
            || self
                .active_sessions
                .values()
                .any(|active| active.device_id == token.device_id && active.ordinal == token.ordinal)
        {
            return false;
        }
        self.active_sessions.insert(token.session_id.clone(), token.clone());
        true
    }

    fn perform_transactional_setup(&mut self, token: &GenerationToken) -> Option<FakeStageFault> {
        self.setup_tokens.insert(token.session_id.clone(), token.clone());
        for resource in FakeSessionSetupResource::ALL {
            self.active_setup_resources.entry(token.session_id.clone()).or_default().push(resource);
            self.record_setup(FakeSessionSetupJournalAction::Started, resource, token);
            if let Some(fault) = self.setup_faults.get(&resource).cloned() {
                self.rollback_setup(token, fault.resource_absence_proven);
                return Some(fault);
            }
        }
        None
    }

    fn rollback_setup(&mut self, token: &GenerationToken, absence_proven: bool) {
        let Some(resources) = self.active_setup_resources.get(&token.session_id).cloned() else { return };
        for resource in resources.into_iter().rev() {
            self.record_setup(FakeSessionSetupJournalAction::RolledBack, resource, token);
        }
        if absence_proven {
            self.active_setup_resources.remove(&token.session_id);
            self.setup_tokens.remove(&token.session_id);
        }
    }

    fn active_setup_resource_count(&self, device_id: Option<&DeviceId>) -> usize {
        let Some(device_id) = device_id else {
            return self.active_setup_resources.values().map(Vec::len).sum();
        };
        self.setup_tokens
            .values()
            .filter(|token| token.device_id == *device_id)
            .map(|token| self.active_setup_resources.get(&token.session_id).map_or(0, Vec::len))
            .sum()
    }

    fn clear_setup_resources(&mut self, device_id: &DeviceId) {
        let tokens: Vec<GenerationToken> =
            self.setup_tokens.values().filter(|token| token.device_id == *device_id).cloned().collect();
        for token in tokens {
            self.rollback_setup(&token, true);
        }
    }

    fn record_setup(
        &mut self,
        action: FakeSessionSetupJournalAction,
        resource: FakeSessionSetupResource,
        token: &GenerationToken,
    ) {
        self.sequence = self.sequence.wrapping_add(1);
        self.setup_journal.push(FakeSessionSetupJournalEntry {
            sequence: self.sequence,
            device_id: token.device_id.clone(),
            session_id: token.session_id.clone(),
            resource,
            action,
        });
    }

    fn deactivate(&mut self, token: &GenerationToken) {
        if self.active_sessions.get(&token.session_id) == Some(token) {
            self.active_sessions.remove(&token.session_id);
        }
    }

    fn clear_active_sessions(&mut self, device_id: &DeviceId) {
        self.active_sessions.retain(|_, token| token.device_id != *device_id);
    }

    /// A reboot inside the Session: the device gets a new boot, the Session keeps its generation.
    fn restart_in_session(&mut self, token: &GenerationToken) -> TrailResult<DeviceRestartResult> {
        self.in_session_restarts.push(token.session_id.clone());
        let Some(current) = self.devices.iter().find(|device| device.device_id == token.device_id).cloned() else {
            return Err(TrailError::new(TrailErrorCode::DeviceNotFound, "The fake device is gone."));
        };
        let mut rebooted = current.clone();
        rebooted.observed_state = DeviceObservedState::Started;
        rebooted.boot_identity =
            Some(format!("rebooted-{}-{}", self.in_session_restarts.len(), current.device_id.native_identifier()));
        rebooted.session_readiness = SessionReadiness::Ready;
        rebooted.observed_monotonic_nanoseconds = current.observed_monotonic_nanoseconds + 1;
        self.replace(rebooted.clone());
        Ok(DeviceRestartResult { device: rebooted, was_stopped: false })
    }
}

fn not_found(device_id: &DeviceId) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotFound, "The fake device was not found.")
        .detail("deviceId", device_id.as_str())
}

/// The fake's in-memory state, shared with its connections.
#[derive(Clone)]
struct SharedState(Arc<Mutex<FakeAdapterState>>);

impl SharedState {
    fn lock(&self) -> MutexGuard<'_, FakeAdapterState> {
        locked(&self.0)
    }

    /// Records the stage, waits at its barrier, then fails with its fault if one is set.
    async fn pass(
        &self,
        stage: FakeSessionStage,
        device_id: Option<&DeviceId>,
        session_id: Option<&str>,
        detail: String,
    ) -> Result<(), FakeStageFault> {
        let barrier = {
            let mut state = self.lock();
            let barrier = state.barrier(stage);
            state.record(stage, device_id, session_id, detail);
            barrier
        };
        barrier.arrive_and_wait().await;
        let mut state = self.lock();
        match state.faults.get(&stage).cloned() {
            Some(fault) => {
                if fault.once {
                    state.faults.remove(&stage);
                }
                Err(fault)
            }
            None => Ok(()),
        }
    }
}

pub struct FakeSessionAdapter {
    adapter_id: String,
    namespace: DeviceNamespace,
    fold_fixture: Option<Arc<FakeFoldFixture>>,
    state: SharedState,
}

impl FakeSessionAdapter {
    pub fn new(devices: Vec<DeviceDescriptor>) -> Self {
        Self::with_fixtures("fake-ios-simulator", DeviceNamespace::IosSimulator, devices, None, None, None)
    }

    pub fn with_fixtures(
        adapter_id: impl Into<String>,
        namespace: DeviceNamespace,
        devices: Vec<DeviceDescriptor>,
        output_fixture: Option<FakeOutputFixture>,
        input_fixture: Option<FakeInputFixture>,
        fold_fixture: Option<Arc<FakeFoldFixture>>,
    ) -> Self {
        Self {
            adapter_id: adapter_id.into(),
            namespace,
            fold_fixture,
            state: SharedState(Arc::new(Mutex::new(FakeAdapterState {
                devices,
                output_fixture,
                input_fixture,
                screenshots: VecDeque::new(),
                perception_sequences: HashMap::new(),
                perception_sequence_indices: HashMap::new(),
                events: Vec::new(),
                faults: HashMap::new(),
                setup_faults: HashMap::new(),
                barriers: HashMap::new(),
                active_sessions: HashMap::new(),
                setup_tokens: HashMap::new(),
                active_setup_resources: HashMap::new(),
                setup_journal: Vec::new(),
                sequence: 0,
                teardown_absence_proven: true,
                recovery_absence_proven: true,
                live_power_states: HashMap::new(),
                preferred_routes: HashSet::new(),
                restarts_in_session: false,
                in_session_restarts: Vec::new(),
                deleted_device_ids: Vec::new(),
            }))),
        }
    }

    pub fn set_devices(&self, devices: Vec<DeviceDescriptor>) {
        self.state.lock().devices = devices;
    }

    pub fn set_output_fixture(&self, fixture: Option<FakeOutputFixture>) {
        self.state.lock().output_fixture = fixture;
    }

    pub fn set_input_fixture(&self, fixture: Option<FakeInputFixture>) {
        self.state.lock().input_fixture = fixture;
    }

    pub fn set_screenshot_sequence(&self, screenshots: Vec<PlatformScreenshot>) {
        self.state.lock().screenshots = screenshots.into();
    }

    pub fn set_perception_sequence(&self, observations: Vec<PlatformPerceptionObservation>, application_id: &str) {
        let mut state = self.state.lock();
        state.perception_sequences.insert(application_id.to_owned(), observations);
        state.perception_sequence_indices.insert(application_id.to_owned(), 0);
    }

    pub fn set_fault(&self, fault: Option<FakeStageFault>, stage: FakeSessionStage) {
        let mut state = self.state.lock();
        match fault {
            Some(fault) => state.faults.insert(stage, fault),
            None => state.faults.remove(&stage),
        };
    }

    pub fn set_setup_fault(&self, fault: Option<FakeStageFault>, resource: FakeSessionSetupResource) {
        let mut state = self.state.lock();
        match fault {
            Some(fault) => state.setup_faults.insert(resource, fault),
            None => state.setup_faults.remove(&resource),
        };
    }

    /// What the power watch reads; `None` (the default) is an adapter without a cheap read.
    pub fn set_live_power_state(&self, value: Option<DeviceObservedState>, device_id: &DeviceId) {
        let mut state = self.state.lock();
        match value {
            Some(value) => state.live_power_states.insert(device_id.clone(), value),
            None => state.live_power_states.remove(device_id),
        };
    }

    /// Whether a better route than the live Session's is usable (default: none).
    pub fn set_preferred_route_available(&self, value: bool, device_id: &DeviceId) {
        let mut state = self.state.lock();
        if value {
            state.preferred_routes.insert(device_id.clone());
        } else {
            state.preferred_routes.remove(device_id);
        }
    }

    pub fn set_teardown_absence_proven(&self, value: bool) {
        self.state.lock().teardown_absence_proven = value;
    }

    pub fn set_recovery_absence_proven(&self, value: bool) {
        self.state.lock().recovery_absence_proven = value;
    }

    /// Sessions created from now on restart their device inside themselves
    /// (`DeviceRestartInSessionConnection`).
    pub fn set_restarts_in_session(&self, value: bool) {
        self.state.lock().restarts_in_session = value;
    }

    /// The Sessions (by id) that restarted their device inside themselves, in order.
    pub fn in_session_restarts(&self) -> Vec<String> {
        self.state.lock().in_session_restarts.clone()
    }

    /// The devices `delete_device` removed, in order.
    pub fn deleted_devices(&self) -> Vec<DeviceId> {
        self.state.lock().deleted_device_ids.clone()
    }

    pub fn barrier(&self, stage: FakeSessionStage) -> Arc<FakeStageBarrier> {
        self.state.lock().barrier(stage)
    }

    pub fn recorded_events(&self) -> Vec<FakeRuntimeEvent> {
        self.state.lock().events.clone()
    }

    pub fn recorded_setup_journal(&self) -> Vec<FakeSessionSetupJournalEntry> {
        self.state.lock().setup_journal.clone()
    }

    pub fn active_setup_resource_count(&self, device_id: Option<&DeviceId>) -> usize {
        self.state.lock().active_setup_resource_count(device_id)
    }

    pub fn active_session_count(&self) -> usize {
        self.state.lock().active_sessions.len()
    }

    pub fn resource_ledger(&self) -> FakeAdapterResourceLedger {
        let state = self.state.lock();
        let (mut continuations, mut observers) = (0, 0);
        for barrier in state.barriers.values() {
            let (blocked, observing) = barrier.pending_resource_counts();
            continuations += blocked;
            observers += observing;
        }
        FakeAdapterResourceLedger {
            active_connections: state.active_sessions.len(),
            pending_barrier_continuations: continuations,
            pending_barrier_observers: observers,
            owned_tasks: 0,
            owned_timers: 0,
            owned_child_processes: 0,
            owned_file_descriptors: 0,
        }
    }

    pub fn create_count(&self) -> usize {
        self.state.lock().events.iter().filter(|event| event.stage == FakeSessionStage::Create).count()
    }
}

impl Capabilities for FakeSessionAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for FakeSessionAdapter {
    fn adapter_id(&self) -> String {
        self.adapter_id.clone()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        self.state.pass(FakeSessionStage::Discovery, None, None, String::new()).await.map_err(|fault| fault.error)?;
        Ok(self.state.lock().devices.clone())
    }
}

#[async_trait]
impl SessionAdapter for FakeSessionAdapter {
    fn namespace(&self) -> DeviceNamespace {
        self.namespace
    }

    async fn resolve_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        self.state
            .pass(FakeSessionStage::Resolve, Some(device_id), None, String::new())
            .await
            .map_err(|fault| fault.error)?;
        self.state.lock().device(device_id)
    }

    async fn start_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStartResult> {
        self.state
            .pass(FakeSessionStage::Start, Some(device_id), None, String::new())
            .await
            .map_err(|fault| fault.error)?;
        let mut state = self.state.lock();
        let device = state.device(device_id)?;
        if device.observed_state == DeviceObservedState::Started {
            return Ok(DeviceStartResult { device, already_started: true });
        }
        let mut started = device;
        started.observed_state = DeviceObservedState::Started;
        started.boot_identity = Some(format!("started-{}", device_id.native_identifier()));
        started.session_readiness = SessionReadiness::Ready;
        state.replace(started.clone());
        Ok(DeviceStartResult { device: started, already_started: false })
    }

    async fn stop_device(&self, device_id: &DeviceId) -> TrailResult<DeviceStopResult> {
        self.state
            .pass(FakeSessionStage::Stop, Some(device_id), None, String::new())
            .await
            .map_err(|fault| fault.error)?;
        let mut state = self.state.lock();
        let device = state.device(device_id)?;
        if device.observed_state == DeviceObservedState::Stopped {
            return Ok(DeviceStopResult { device, already_stopped: true });
        }
        let mut stopped = device;
        stopped.observed_state = DeviceObservedState::Stopped;
        stopped.boot_identity = None;
        stopped.session_readiness = SessionReadiness::NotProbed;
        state.replace(stopped.clone());
        Ok(DeviceStopResult { device: stopped, already_stopped: false })
    }

    async fn check_preparation(&self, device_id: &DeviceId) -> TrailResult<()> {
        if self.namespace != DeviceNamespace::IosDevice {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "Select an iPhone."));
        }
        self.state.lock().device(device_id).map(|_| ())
    }

    async fn prepare_device(&self, device_id: &DeviceId) -> TrailResult<()> {
        self.state
            .pass(FakeSessionStage::PrepareDevice, Some(device_id), None, String::new())
            .await
            .map_err(|fault| fault.error)
    }

    /// The device leaves the fake host: it is no longer discovered. It must be stopped first.
    async fn delete_device(&self, device_id: &DeviceId) -> TrailResult<DeviceDeleteResult> {
        let mut state = self.state.lock();
        let device = state.device(device_id)?;
        if device.observed_state != DeviceObservedState::Stopped {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The fake device must be stopped before it is deleted.",
            )
            .detail("deviceId", device_id.as_str()));
        }
        state.devices.retain(|device| device.device_id != *device_id);
        state.deleted_device_ids.push(device_id.clone());
        Ok(DeviceDeleteResult { device_id: device_id.clone(), was_running: false })
    }

    async fn create_session(
        &self,
        device: &DeviceDescriptor,
        token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        let setup_failure = |fault: FakeStageFault| SessionSetupFailure {
            error: fault.error,
            resource_absence_proven: fault.resource_absence_proven,
        };
        self.state
            .pass(FakeSessionStage::Create, Some(&device.device_id), Some(&token.session_id), String::new())
            .await
            .map_err(setup_failure)?;
        let (output_fixture, input_fixture, restarts_in_session) = {
            let mut state = self.state.lock();
            if let Some(fault) = state.perform_transactional_setup(token) {
                return Err(setup_failure(fault));
            }
            if !state.activate(token) {
                state.rollback_setup(token, false);
                return Err(SessionSetupFailure {
                    error: TrailError::new(
                        TrailErrorCode::RunnerUnavailable,
                        "The fake detected a duplicate active Session generation.",
                    ),
                    resource_absence_proven: false,
                });
            }
            (state.output_fixture.clone(), state.input_fixture.clone(), state.restarts_in_session)
        };
        let kind = match (&output_fixture, &input_fixture) {
            _ if restarts_in_session => FakeConnectionKind::Restarting,
            (Some(_), Some(_)) => FakeConnectionKind::OutputInput,
            _ if self.fold_fixture.is_some() => FakeConnectionKind::Fold,
            (Some(_), None) => FakeConnectionKind::Output,
            (None, Some(_)) => FakeConnectionKind::Input,
            (None, None) => FakeConnectionKind::Plain,
        };
        Ok(Arc::new(FakeConnection {
            kind,
            token: token.clone(),
            state: self.state.clone(),
            did_shutdown: AtomicBool::new(false),
            output: output_fixture,
            input: input_fixture,
            fold: self.fold_fixture.clone(),
        }))
    }

    async fn live_power_state(&self, device_id: &DeviceId) -> Option<DeviceObservedState> {
        self.state.lock().live_power_states.get(device_id).copied()
    }

    async fn live_preferred_route_available(&self, device_id: &DeviceId) -> bool {
        self.state.lock().preferred_routes.contains(device_id)
    }

    async fn recover_session_absence(&self, device_id: &DeviceId) -> SessionTeardownReport {
        if let Err(fault) = self.state.pass(FakeSessionStage::Recover, Some(device_id), None, String::new()).await {
            return SessionTeardownReport::new(
                fault.resource_absence_proven,
                vec![CleanupFailure::new(device_id.as_str(), fault.error.code, fault.error.message)],
            );
        }
        let mut state = self.state.lock();
        if state.recovery_absence_proven {
            state.clear_active_sessions(device_id);
            state.clear_setup_resources(device_id);
            return SessionTeardownReport::new(true, Vec::new());
        }
        // Like a physical adapter: a device out of reach says so.
        if state.live_power_states.get(device_id) != Some(&DeviceObservedState::Unavailable) {
            return SessionTeardownReport::new(false, Vec::new());
        }
        SessionTeardownReport::new(
            false,
            vec![CleanupFailure::new(self.adapter_id.as_str(), TrailErrorCode::DeviceNotReady, "device out of reach")],
        )
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        match self.state.pass(FakeSessionStage::AdapterShutdown, None, None, String::new()).await {
            Ok(()) => Vec::new(),
            Err(fault) => vec![CleanupFailure::new(self.adapter_id.as_str(), fault.error.code, fault.error.message)],
        }
    }
}

/// Which capabilities a fake connection offers, from the fixtures its adapter had.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum FakeConnectionKind {
    /// Screen, Perception, the screen stream, input, the screen reader, visual samples with a
    /// subscription for them and, with a fold fixture, the hinge and orientation.
    OutputInput,
    /// The hinge and orientation only.
    Fold,
    /// Screen, Perception, the screen stream and, with a subscription for them, visual samples.
    Output,
    /// Input and the screen reader.
    Input,
    /// A reboot inside the Session.
    Restarting,
    /// Ping and teardown, and the preparation for daemon shutdown.
    Plain,
}

struct FakeConnection {
    kind: FakeConnectionKind,
    token: GenerationToken,
    state: SharedState,
    did_shutdown: AtomicBool,
    output: Option<FakeOutputFixture>,
    input: Option<FakeInputFixture>,
    fold: Option<Arc<FakeFoldFixture>>,
}

impl FakeConnection {
    async fn pass(&self, stage: FakeSessionStage, detail: String) -> TrailResult<()> {
        self.state
            .pass(stage, Some(&self.token.device_id), Some(&self.token.session_id), detail)
            .await
            .map_err(|fault| fault.error)
    }

    fn output(&self) -> TrailResult<&FakeOutputFixture> {
        self.output
            .as_ref()
            .ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "The fake has no screen."))
    }

    fn offer_visual_samples(self: Arc<Self>, request: &mut CapabilityRequest) {
        if self.output.as_ref().is_some_and(|output| output.visual_observation_subscription.is_some()) {
            request.offer::<dyn VisualOutputConnection>(|| self.clone());
        }
    }

    fn input(&self) -> TrailResult<&FakeInputFixture> {
        self.input
            .as_ref()
            .ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "The fake has no input."))
    }

    fn require_fold(&self) -> TrailResult<&FakeFoldFixture> {
        self.fold.as_deref().ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Session's device has no hinge to read or move.",
            )
            .detail("capability", "fold")
        })
    }

    async fn record_shutdown_completion(&self) {
        // The completion stage carries no fault.
        let _ = self.pass(FakeSessionStage::ShutdownComplete, String::new()).await;
    }

    fn input_detail(request: &PlatformInputActionRequest) -> String {
        let kind = match &request.action {
            PlatformInputAction::Physical(action) => {
                format!("physical:{}", InputAction::Physical(action.clone()).summary().kind.as_str())
            }
            PlatformInputAction::Element(action) => {
                let kind = match action {
                    PlatformElementInputAction::Tap { .. } => InputActionKind::Tap,
                    PlatformElementInputAction::DoubleTap { .. } => InputActionKind::DoubleTap,
                    PlatformElementInputAction::LongPress { .. } => InputActionKind::LongPress,
                    PlatformElementInputAction::Type { .. } => InputActionKind::Type,
                    PlatformElementInputAction::Fill { .. } => InputActionKind::Fill,
                };
                format!("element:{}", kind.as_str())
            }
        };
        if request.scrolls_past_screen_reader { format!("{kind}+pastScreenReader") } else { kind }
    }
}

impl Capabilities for FakeConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        match self.kind {
            FakeConnectionKind::OutputInput => {
                request
                    .offer::<dyn ScreenOutputConnection>(|| self.clone())
                    .offer::<dyn PerceptionOutputConnection>(|| self.clone())
                    .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
                    .offer::<dyn ScreenVideoConnection>(|| self.clone())
                    .offer::<dyn InputConnection>(|| self.clone())
                    .offer::<dyn ScreenReaderStateConnection>(|| self.clone())
                    .offer::<dyn DeviceFoldConnection>(|| self.clone())
                    .offer::<dyn DeviceOrientationConnection>(|| self.clone());
                self.offer_visual_samples(request);
            }
            FakeConnectionKind::Fold => {
                request
                    .offer::<dyn DeviceFoldConnection>(|| self.clone())
                    .offer::<dyn DeviceOrientationConnection>(|| self.clone());
            }
            FakeConnectionKind::Output => {
                request
                    .offer::<dyn ScreenOutputConnection>(|| self.clone())
                    .offer::<dyn PerceptionOutputConnection>(|| self.clone())
                    .offer::<dyn ScreenStreamOutputConnection>(|| self.clone())
                    .offer::<dyn ScreenVideoConnection>(|| self.clone());
                self.offer_visual_samples(request);
            }
            FakeConnectionKind::Input => {
                request
                    .offer::<dyn InputConnection>(|| self.clone())
                    .offer::<dyn ScreenReaderStateConnection>(|| self.clone());
            }
            FakeConnectionKind::Restarting => {
                request.offer::<dyn DeviceRestartInSessionConnection>(|| self.clone());
            }
            FakeConnectionKind::Plain => {
                request.offer::<dyn RuntimeShutdownPreparingConnection>(|| self.clone());
            }
        }
    }
}

#[async_trait]
impl DeviceSessionConnection for FakeConnection {
    async fn ping(&self) -> TrailResult<()> {
        self.pass(FakeSessionStage::Ping, String::new()).await
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        if self.did_shutdown.swap(true, Ordering::AcqRel) {
            return SessionTeardownReport::new(true, Vec::new());
        }
        let fault = self
            .state
            .pass(FakeSessionStage::Shutdown, Some(&self.token.device_id), Some(&self.token.session_id), String::new())
            .await
            .err();
        let report = {
            let mut state = self.state.lock();
            match fault {
                Some(fault) => {
                    if fault.resource_absence_proven {
                        state.rollback_setup(&self.token, true);
                        state.deactivate(&self.token);
                    }
                    SessionTeardownReport::new(
                        fault.resource_absence_proven,
                        vec![CleanupFailure::new(
                            self.token.session_id.as_str(),
                            fault.error.code,
                            fault.error.message,
                        )],
                    )
                }
                None => {
                    let proven = state.teardown_absence_proven;
                    if proven {
                        state.rollback_setup(&self.token, true);
                        state.deactivate(&self.token);
                    }
                    SessionTeardownReport::new(proven, Vec::new())
                }
            }
        };
        self.record_shutdown_completion().await;
        report
    }
}

#[async_trait]
impl RuntimeShutdownPreparingConnection for FakeConnection {
    async fn prepare_for_runtime_shutdown(&self) {
        self.state.lock().record(
            FakeSessionStage::PrepareShutdown,
            Some(&self.token.device_id),
            Some(&self.token.session_id),
            String::new(),
        );
    }
}

#[async_trait]
impl DeviceRestartInSessionConnection for FakeConnection {
    async fn restart_in_session(&self) -> TrailResult<DeviceRestartResult> {
        self.state.lock().restart_in_session(&self.token)
    }
}

#[async_trait]
impl ScreenOutputConnection for FakeConnection {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.pass(FakeSessionStage::Screen, String::new()).await?;
        Ok(self.output()?.screen)
    }

    async fn capture_screenshot(&self) -> TrailResult<PlatformScreenshot> {
        self.pass(FakeSessionStage::Screenshot, String::new()).await?;
        let fallback = &self.output()?.screenshot;
        Ok(self.state.lock().screenshots.pop_front().unwrap_or_else(|| fallback.clone()))
    }
}

#[async_trait]
impl PerceptionOutputConnection for FakeConnection {
    async fn capture_perception(&self, request: &PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.pass(FakeSessionStage::Perception, request.application_id.clone()).await?;
        let fallback = self.output()?.perception_by_application_id.get(&request.application_id);
        self.state.lock().next_perception(&request.application_id, fallback).ok_or_else(|| {
            TrailError::new(
                TrailErrorCode::ApplicationNotForeground,
                "The requested fake application is not in the foreground.",
            )
        })
    }
}

#[async_trait]
impl ScreenStreamOutputConnection for FakeConnection {
    async fn open_screen_stream(&self) -> TrailResult<Arc<dyn PlatformScreenStreamSubscription>> {
        self.pass(FakeSessionStage::Stream, String::new()).await?;
        self.output()?.screen_stream_subscription.clone().ok_or_else(|| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The fake screen stream is unavailable.")
        })
    }
}

#[async_trait]
impl ScreenVideoConnection for FakeConnection {
    async fn start_screen_video(
        &self,
        request: ScreenVideoRequest,
    ) -> TrailResult<Arc<dyn PlatformScreenVideoRecording>> {
        let Some(screen_video) = self.output()?.screen_video.as_ref() else {
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "The fake screen cannot be recorded."));
        };
        let recording: Arc<dyn PlatformScreenVideoRecording> = screen_video.start(&request)?;
        Ok(recording)
    }
}

/// The fixture's one visual subscription, handed out to every observer.
struct SharedVisualSubscription(Arc<dyn PlatformVisualObservationSubscription>);

#[async_trait]
impl PlatformVisualObservationSubscription for SharedVisualSubscription {
    async fn latest(&self) -> Result<PlatformVisualSample, TrailError> {
        self.0.latest().await
    }

    fn cancel(&self) {
        self.0.cancel();
    }
}

#[async_trait]
impl VisualOutputConnection for FakeConnection {
    async fn open_visual_observation(&self) -> Result<Box<dyn PlatformVisualObservationSubscription>, TrailError> {
        self.pass(FakeSessionStage::Visual, String::new()).await?;
        let Some(subscription) = self.output()?.visual_observation_subscription.clone() else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The fake visual observation is unavailable.",
            ));
        };
        Ok(Box::new(SharedVisualSubscription(subscription)))
    }
}

#[async_trait]
impl InputConnection for FakeConnection {
    fn element_grounding(&self) -> ElementGrounding {
        self.input.as_ref().map_or(ElementGrounding::Platform, |input| input.element_grounding)
    }

    async fn perform_input(&self, request: PlatformInputActionRequest) -> Result<PlatformActionResult, TrailError> {
        self.pass(FakeSessionStage::Input, Self::input_detail(&request)).await?;
        self.input()?.perform(&request.action)
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> Result<(), TrailError> {
        let detail = format!("interactivePointer:{}:{}", event.phase().as_str(), event.sequence);
        self.pass(FakeSessionStage::Input, detail).await?;
        self.input()?.perform_interactive_pointer(&event)
    }
}

#[async_trait]
impl ScreenReaderStateConnection for FakeConnection {
    async fn screen_reader_state(&self) -> Result<Option<ScreenReaderState>, TrailError> {
        Ok(self.input()?.screen_reader.clone())
    }
}

#[async_trait]
impl DeviceFoldConnection for FakeConnection {
    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        Ok(self.require_fold()?.state())
    }

    async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        self.require_fold()?.apply(&request)
    }

    async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        self.require_fold()?.drive(drive);
        Ok(())
    }
}

#[async_trait]
impl DeviceOrientationConnection for FakeConnection {
    async fn set_device_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.require_fold()?.turn(orientation);
        Ok(())
    }
}
