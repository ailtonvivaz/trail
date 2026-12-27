//! Input a person drives live through a Session: a mirror's pointer and a hardware button, each
//! edge in order with every other change, and what a running Scenario still lets through.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{Capabilities, CapabilityRequest, DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceDescriptor, DeviceDiscoveryProvider};
use trail_runtime::{
    CleanupFailure, DeviceSessionConnection, ElementGrounding, GenerationToken, HardwareButton, HardwareButtonPhase,
    InputConnection, InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PlatformActionResult,
    PlatformInputActionRequest, SessionClaimKind, SessionClientKind, SessionOwnerRequest, SessionSetupFailure,
    SessionTeardownReport,
};
use trail_session::testing::FakeStageBarrier;
use trail_session::{RuntimeCoordinator, RuntimePolicy, SessionAdapter};

use crate::input_apps::support::{device_id, owner, runtime_with, started_device};

/// What reached the device, in order.
#[derive(Clone, Default)]
struct Ledger(Arc<Mutex<Vec<String>>>);

impl Ledger {
    fn record(&self, entry: String) {
        self.0.lock().unwrap().push(entry);
    }

    fn entries(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }
}

struct LiveInputConnection {
    ledger: Ledger,
}

impl Capabilities for LiveInputConnection {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn InputConnection>(|| self.clone());
    }
}

#[async_trait]
impl DeviceSessionConnection for LiveInputConnection {
    async fn ping(&self) -> TrailResult<()> {
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }
}

#[async_trait]
impl InputConnection for LiveInputConnection {
    fn element_grounding(&self) -> ElementGrounding {
        ElementGrounding::Platform
    }

    async fn perform_input(&self, _request: PlatformInputActionRequest) -> Result<PlatformActionResult, TrailError> {
        Err(TrailError::new(TrailErrorCode::InputUnsupported, "Only live input reaches this fixture."))
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> Result<(), TrailError> {
        self.ledger.record(format!("pointer:{}:{}", event.phase().as_str(), event.sequence));
        Ok(())
    }

    async fn perform_hardware_button(
        &self,
        button: HardwareButton,
        phase: HardwareButtonPhase,
    ) -> Result<(), TrailError> {
        self.ledger.record(format!("button:{}:{}", button.as_str(), phase.as_str()));
        Ok(())
    }
}

struct LiveInputAdapter {
    device: DeviceDescriptor,
    ledger: Ledger,
}

impl Capabilities for LiveInputAdapter {}

#[async_trait]
impl DeviceDiscoveryProvider for LiveInputAdapter {
    fn adapter_id(&self) -> String {
        "live-input-adapter".to_owned()
    }

    async fn discover_devices(&self) -> TrailResult<Vec<DeviceDescriptor>> {
        Ok(vec![self.device.clone()])
    }
}

#[async_trait]
impl SessionAdapter for LiveInputAdapter {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn resolve_device(&self, _device_id: &DeviceId) -> TrailResult<DeviceDescriptor> {
        Ok(self.device.clone())
    }

    async fn create_session(
        &self,
        _device: &DeviceDescriptor,
        _token: &GenerationToken,
        _policy: &RuntimePolicy,
    ) -> Result<Arc<dyn DeviceSessionConnection>, SessionSetupFailure> {
        Ok(Arc::new(LiveInputConnection { ledger: self.ledger.clone() }))
    }

    async fn recover_session_absence(&self, _device_id: &DeviceId) -> SessionTeardownReport {
        SessionTeardownReport::new(true, Vec::new())
    }

    async fn shutdown_adapter(&self) -> Vec<CleanupFailure> {
        Vec::new()
    }
}

struct Fixture {
    device: DeviceDescriptor,
    runtime: Arc<RuntimeCoordinator>,
    ledger: Ledger,
}

fn fixture() -> Fixture {
    let device = started_device(&device_id("live-input"), "boot-live-input");
    let ledger = Ledger::default();
    let adapter = Arc::new(LiveInputAdapter { device: device.clone(), ledger: ledger.clone() });
    Fixture { device, runtime: runtime_with(vec![adapter], 0).unwrap().runtime, ledger }
}

fn live_owner(suffix: &str) -> SessionOwnerRequest {
    owner(SessionClientKind::Test, &format!("live-{suffix}"), "live.input", &format!("live-{suffix}"))
}

fn frame(sequence: u64, phase: InteractivePointerPhase) -> InteractivePointerEvent {
    let point = NormalizedPoint::new(0.3, 0.3).unwrap();
    InteractivePointerEvent::together("g1", sequence, phase, &[point]).unwrap()
}

#[tokio::test]
async fn a_live_pointer_reaches_the_device_frame_by_frame_in_the_order_it_came() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &live_owner("pointer")).await.unwrap();
    for (sequence, phase) in
        [(1, InteractivePointerPhase::Began), (2, InteractivePointerPhase::Moved), (3, InteractivePointerPhase::Ended)]
    {
        handle.access().perform_interactive_pointer(frame(sequence, phase)).await.unwrap();
    }
    assert_eq!(fixture.ledger.entries(), ["pointer:began:1", "pointer:moved:2", "pointer:ended:3"]);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn a_hardware_button_edge_reaches_the_device_in_order_with_the_other_changes() {
    let fixture = fixture();
    let handle = fixture.runtime.open_session(&fixture.device.device_id, &live_owner("button")).await.unwrap();
    let access = handle.access();
    access.perform_hardware_button(HardwareButton::VolumeUp, HardwareButtonPhase::Down).await.unwrap();
    let between = access.perform_ordered_mutation("between", true, || async { Ok(()) }).await.unwrap();
    access.perform_hardware_button(HardwareButton::VolumeUp, HardwareButtonPhase::Up).await.unwrap();
    let after = access.perform_ordered_mutation("after", true, || async { Ok(()) }).await.unwrap();
    // Each edge took its own place in the order: the down edge was 1, the up edge 3.
    assert_eq!([between.sequence, after.sequence], [2, 4]);
    assert_eq!(fixture.ledger.entries(), ["button:volumeUp:down", "button:volumeUp:up"]);
    handle.close();
    fixture.runtime.shutdown().await;
}

#[tokio::test]
async fn while_a_scenario_runs_another_lease_cannot_press_or_touch_down_but_still_releases_and_lifts() {
    let fixture = fixture();
    let run = Arc::new(fixture.runtime.open_session(&fixture.device.device_id, &live_owner("run")).await.unwrap());
    let other = fixture.runtime.open_session(&fixture.device.device_id, &live_owner("other")).await.unwrap();
    let hold = Arc::new(FakeStageBarrier::new(false));
    let claim = {
        let (run, hold) = (run.clone(), hold.clone());
        tokio::spawn(async move {
            run.with_claim(SessionClaimKind::ScenarioRun, |_| async move {
                hold.arrive_and_wait().await;
                Ok(())
            })
            .await
        })
    };
    hold.wait_for_arrivals(1).await;

    let access = other.access();
    let pressed = access.perform_hardware_button(HardwareButton::Power, HardwareButtonPhase::Down).await;
    assert_eq!(pressed.unwrap_err().code, TrailErrorCode::ClaimConflict);
    access.perform_hardware_button(HardwareButton::Power, HardwareButtonPhase::Up).await.unwrap();
    let touched = access.perform_interactive_pointer(frame(1, InteractivePointerPhase::Began)).await;
    assert_eq!(touched.unwrap_err().code, TrailErrorCode::ClaimConflict);
    access.perform_interactive_pointer(frame(2, InteractivePointerPhase::Ended)).await.unwrap();
    // Only the releases reached the device.
    assert_eq!(fixture.ledger.entries(), ["button:power:up", "pointer:ended:2"]);

    hold.open();
    claim.await.unwrap().unwrap();
    run.close();
    other.close();
    fixture.runtime.shutdown().await;
}
