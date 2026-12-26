//! Shaping the proxy's traffic to a network condition: shared bandwidth budgets, round-trip
//! latency, loss and offline, and the timing of what was actually imposed.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::Duration;

use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};

use crate::tools::network_condition_models::NetworkCondition;
use crate::tools::network_event_models::{NetworkTimingPhase, NetworkTimingPhaseKind};

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// One pending pacing delay. Dropping it cancels the wait.
pub type NetworkConditionWait = Pin<Box<dyn Future<Output = ()> + Send>>;

/// Turns a condition's delay into a wait. Production waits on the runtime clock; a test records
/// the delays and lets them pass at once.
#[derive(Clone)]
pub struct NetworkConditionWaitScheduler(Arc<dyn Fn(u64) -> NetworkConditionWait + Send + Sync>);

impl NetworkConditionWaitScheduler {
    pub fn new(schedule: impl Fn(u64) -> NetworkConditionWait + Send + Sync + 'static) -> Self {
        Self(Arc::new(schedule))
    }

    /// Sleeps `nanoseconds` on `clock`; zero is ready at once.
    pub fn clock(clock: SharedClock) -> Self {
        Self::new(move |nanoseconds| {
            let clock = clock.clone();
            Box::pin(async move {
                if nanoseconds > 0 {
                    clock.sleep_for(Duration::from_nanos(nanoseconds)).await;
                }
            })
        })
    }

    pub fn schedule(&self, nanoseconds: u64) -> NetworkConditionWait {
        (self.0)(nanoseconds)
    }
}

/// Why a condition refused a flow before it reached the network.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum NetworkConditionRejection {
    Offline,
    Loss,
}

impl NetworkConditionRejection {
    pub const fn code(self) -> &'static str {
        match self {
            Self::Offline => "NETWORK_OFFLINE",
            Self::Loss => "NETWORK_LOSS",
        }
    }

    pub const fn message(self) -> &'static str {
        match self {
            Self::Offline => "Request blocked by the active offline Network condition.",
            Self::Loss => "Request dropped by the active Network condition.",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NetworkConditionRuntimeState {
    pub condition: NetworkCondition,
    pub generation: u64,
}

#[derive(Debug, Clone, Copy)]
struct Measurement {
    start_nanoseconds: u64,
    duration_nanoseconds: u64,
}

/// Records only delays the proxy actually imposed. It never fabricates DNS/connect/TLS phases;
/// unobserved upstream processing remains represented by `totalMilliseconds` alone.
#[derive(Debug)]
pub struct NetworkConditionTimingRecorder {
    started_at_nanoseconds: u64,
    measurements: Mutex<HashMap<NetworkTimingPhaseKind, Measurement>>,
}

impl NetworkConditionTimingRecorder {
    pub fn new(started_at_nanoseconds: u64) -> Self {
        Self { started_at_nanoseconds, measurements: Mutex::new(HashMap::new()) }
    }

    pub fn record(&self, kind: NetworkTimingPhaseKind, delay_nanoseconds: u64, began_at_nanoseconds: u64) {
        if delay_nanoseconds == 0 {
            return;
        }
        let start = began_at_nanoseconds.saturating_sub(self.started_at_nanoseconds);
        let mut measurements = lock(&self.measurements);
        match measurements.get_mut(&kind) {
            Some(current) => {
                current.start_nanoseconds = current.start_nanoseconds.min(start);
                current.duration_nanoseconds = current.duration_nanoseconds.saturating_add(delay_nanoseconds);
            }
            None => {
                measurements
                    .insert(kind, Measurement { start_nanoseconds: start, duration_nanoseconds: delay_nanoseconds });
            }
        }
    }

    pub fn phases(&self) -> TrailResult<Vec<NetworkTimingPhase>> {
        let snapshot = lock(&self.measurements).clone();
        [NetworkTimingPhaseKind::Upload, NetworkTimingPhaseKind::Wait, NetworkTimingPhaseKind::Download]
            .into_iter()
            .filter_map(|kind| {
                snapshot.get(&kind).map(|measurement| {
                    NetworkTimingPhase::new(
                        kind,
                        measurement.start_nanoseconds as f64 / 1_000_000.0,
                        measurement.duration_nanoseconds as f64 / 1_000_000.0,
                    )
                })
            })
            .collect()
    }
}

/// One immutable condition snapshot for a flow. Upload/download gates are intentionally shared
/// with sibling flows admitted under the same generation, so one traffic has one bandwidth budget
/// per direction rather than one full budget per request.
#[derive(Debug, Clone)]
pub struct NetworkFlowConditioner {
    pub condition: NetworkCondition,
    pub generation: u64,
    pub rejection: Option<NetworkConditionRejection>,
    upload: Arc<NetworkAggregateBandwidthGate>,
    download: Arc<NetworkAggregateBandwidthGate>,
}

impl NetworkFlowConditioner {
    pub fn reserve_upload(&self, byte_count: usize) -> u64 {
        self.upload.reserve(byte_count)
    }

    pub fn reserve_round_trip(&self) -> u64 {
        u64::try_from(self.condition.latency_milliseconds).unwrap_or(0).saturating_mul(1_000_000)
    }

    pub fn reserve_download(&self, byte_count: usize) -> u64 {
        self.download.reserve(byte_count)
    }
}

struct CoordinatorState {
    condition: NetworkCondition,
    generation: u64,
    upload: Arc<NetworkAggregateBandwidthGate>,
    download: Arc<NetworkAggregateBandwidthGate>,
}

/// The traffic's current condition and its bandwidth budgets. Applying a condition starts a new
/// generation with fresh budgets; flows already admitted keep the snapshot they were admitted
/// with.
pub struct NetworkConditionCoordinator {
    clock: SharedClock,
    random_unit_interval: Arc<dyn Fn() -> f64 + Send + Sync>,
    state: Mutex<CoordinatorState>,
}

impl NetworkConditionCoordinator {
    pub fn new(clock: SharedClock) -> Self {
        Self::with_random(clock, Arc::new(random_unit_interval))
    }

    pub fn with_random(clock: SharedClock, random_unit_interval: Arc<dyn Fn() -> f64 + Send + Sync>) -> Self {
        let condition = NetworkCondition::UNLIMITED;
        let state = CoordinatorState {
            condition,
            generation: 0,
            upload: Arc::new(NetworkAggregateBandwidthGate::new(condition.up_kbps, clock.clone())),
            download: Arc::new(NetworkAggregateBandwidthGate::new(condition.down_kbps, clock.clone())),
        };
        Self { clock, random_unit_interval, state: Mutex::new(state) }
    }

    pub fn apply(&self, condition: NetworkCondition) -> TrailResult<NetworkConditionRuntimeState> {
        let mut state = lock(&self.state);
        let generation = state
            .generation
            .checked_add(1)
            .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "Network condition generation is exhausted."))?;
        *state = CoordinatorState {
            condition,
            generation,
            upload: Arc::new(NetworkAggregateBandwidthGate::new(condition.up_kbps, self.clock.clone())),
            download: Arc::new(NetworkAggregateBandwidthGate::new(condition.down_kbps, self.clock.clone())),
        };
        Ok(NetworkConditionRuntimeState { condition, generation })
    }

    pub fn clear(&self) -> TrailResult<NetworkConditionRuntimeState> {
        self.apply(NetworkCondition::UNLIMITED)
    }

    pub fn current(&self) -> NetworkConditionRuntimeState {
        let state = lock(&self.state);
        NetworkConditionRuntimeState { condition: state.condition, generation: state.generation }
    }

    pub fn admit_flow(&self) -> NetworkFlowConditioner {
        let state = lock(&self.state);
        let rejection = if state.condition.offline {
            Some(NetworkConditionRejection::Offline)
        } else if state.condition.loss > 0.0 && (self.random_unit_interval)() < state.condition.loss {
            Some(NetworkConditionRejection::Loss)
        } else {
            None
        };
        NetworkFlowConditioner {
            condition: state.condition,
            generation: state.generation,
            rejection,
            upload: state.upload.clone(),
            download: state.download.clone(),
        }
    }
}

/// A uniform value in `[0, 1)`.
fn random_unit_interval() -> f64 {
    let mut bytes = [0u8; 8];
    if getrandom::fill(&mut bytes).is_err() {
        // Without randomness no flow is dropped by loss, rather than every one.
        return 1.0;
    }
    (u64::from_le_bytes(bytes) >> 11) as f64 / (1u64 << 53) as f64
}

/// One direction's bandwidth, shared by every flow of a condition generation: each transfer
/// starts when the previous one would have finished.
pub struct NetworkAggregateBandwidthGate {
    kbps: i64,
    clock: SharedClock,
    available_at_nanoseconds: Mutex<u64>,
}

impl std::fmt::Debug for NetworkAggregateBandwidthGate {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NetworkAggregateBandwidthGate").field("kbps", &self.kbps).finish_non_exhaustive()
    }
}

impl NetworkAggregateBandwidthGate {
    pub fn new(kbps: i64, clock: SharedClock) -> Self {
        Self { kbps, clock, available_at_nanoseconds: Mutex::new(0) }
    }

    /// The delay before `byte_count` bytes may pass.
    pub fn reserve(&self, byte_count: usize) -> u64 {
        if byte_count == 0 || self.kbps <= 0 {
            return 0;
        }
        let mut available_at = lock(&self.available_at_nanoseconds);
        let now = self.clock.now();
        let starts_at = now.max(*available_at);
        let finishes_at = starts_at.saturating_add(Self::transfer_nanoseconds(byte_count, self.kbps));
        *available_at = finishes_at;
        finishes_at - now
    }

    fn transfer_nanoseconds(byte_count: usize, kbps: i64) -> u64 {
        // bytes * 8 / kbps yields milliseconds because kbps is kilobits/second.
        let nanoseconds = (byte_count as f64 * 8.0 / kbps as f64) * 1_000_000.0;
        if !nanoseconds.is_finite() || nanoseconds >= u64::MAX as f64 {
            return u64::MAX;
        }
        nanoseconds.ceil() as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::network_condition_models::NetworkConditionProfile;
    use trail_base::testing::FakeRuntimeClock;

    fn clock(now: u64) -> SharedClock {
        Arc::new(FakeRuntimeClock::new(now))
    }

    #[test]
    fn edge_shares_one_aggregate_bandwidth_budget_across_admitted_flows() {
        let coordinator = NetworkConditionCoordinator::new(clock(1_000_000_000));
        coordinator.apply(NetworkCondition::preset(NetworkConditionProfile::Edge).unwrap()).unwrap();
        let first = coordinator.admit_flow();
        let second = coordinator.admit_flow();
        assert_eq!(first.reserve_download(1_000_000), 33_333_333_334);
        assert_eq!(second.reserve_download(1_000_000), 66_666_666_668);
        assert_eq!(first.reserve_round_trip(), 400_000_000);
    }

    #[test]
    fn profile_replacement_resets_gates_and_admitted_flows_keep_their_snapshot() {
        let coordinator = NetworkConditionCoordinator::new(clock(10_000));
        let edge_state = coordinator.apply(NetworkCondition::preset(NetworkConditionProfile::Edge).unwrap()).unwrap();
        let edge_flow = coordinator.admit_flow();
        let four_g_state =
            coordinator.apply(NetworkCondition::preset(NetworkConditionProfile::FourG).unwrap()).unwrap();
        let four_g_flow = coordinator.admit_flow();
        assert_eq!(edge_state.generation, 1);
        assert_eq!(four_g_state.generation, 2);
        assert_eq!(edge_flow.condition.profile, NetworkConditionProfile::Edge);
        assert_eq!(four_g_flow.condition.profile, NetworkConditionProfile::FourG);
        assert_eq!(edge_flow.reserve_upload(1_000_000), 33_333_333_334);
        assert_eq!(four_g_flow.reserve_upload(1_000_000), 666_666_667);
    }

    #[test]
    fn offline_and_deterministic_loss_reject_a_flow_with_distinct_diagnostics() {
        let coordinator = NetworkConditionCoordinator::with_random(clock(0), Arc::new(|| 0.0));
        coordinator.apply(NetworkCondition::preset(NetworkConditionProfile::Offline).unwrap()).unwrap();
        assert_eq!(coordinator.admit_flow().rejection, Some(NetworkConditionRejection::Offline));
        let loss = NetworkCondition::new(NetworkConditionProfile::Custom, 0, 0, 0, 1.0, false).unwrap();
        coordinator.apply(loss).unwrap();
        assert_eq!(coordinator.admit_flow().rejection, Some(NetworkConditionRejection::Loss));
        coordinator.clear().unwrap();
        assert_eq!(coordinator.admit_flow().rejection, None);
        assert_eq!(NetworkConditionRejection::Offline.code(), "NETWORK_OFFLINE");
        assert_eq!(NetworkConditionRejection::Loss.code(), "NETWORK_LOSS");
    }

    #[test]
    fn timing_records_only_imposed_delays_in_phase_order() {
        let recorder = NetworkConditionTimingRecorder::new(1_000);
        recorder.record(NetworkTimingPhaseKind::Download, 2_000_000, 5_000_000);
        recorder.record(NetworkTimingPhaseKind::Upload, 0, 2_000);
        recorder.record(NetworkTimingPhaseKind::Upload, 1_000_000, 3_000_000);
        recorder.record(NetworkTimingPhaseKind::Upload, 1_000_000, 2_000_000);
        let phases = recorder.phases().unwrap();
        assert_eq!(
            phases.iter().map(|phase| phase.kind).collect::<Vec<_>>(),
            [NetworkTimingPhaseKind::Upload, NetworkTimingPhaseKind::Download]
        );
        assert_eq!(phases[0].duration_milliseconds, 2.0);
        assert_eq!(phases[0].start_milliseconds, 1.999);
    }

    #[test]
    fn the_random_unit_interval_stays_below_one() {
        for _ in 0..1_000 {
            let value = random_unit_interval();
            assert!((0.0..1.0).contains(&value));
        }
    }
}
