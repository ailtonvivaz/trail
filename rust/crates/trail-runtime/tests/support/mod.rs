//! Helpers shared by the runtime's tests.

#![allow(dead_code)]

use trail_runtime::*;

pub fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).unwrap()
}

pub fn geometry(width: f64, height: f64, scale: f64) -> ScreenGeometry {
    ScreenGeometry::new(rect(0.0, 0.0, width, height), None, scale, None, None, None).unwrap()
}

pub fn node(
    index: usize,
    parent: Option<usize>,
    role: PerceptionRole,
    platform_role: &str,
    frame: ScreenRect,
) -> PlatformPerceptionNode {
    PlatformPerceptionNode::new(index, parent, role, platform_role, frame, true)
}

pub fn build(
    application_id: &str,
    geometry: ScreenGeometry,
    nodes: Vec<PlatformPerceptionNode>,
) -> PerceptionSnapshot {
    build_observation(PlatformPerceptionObservation::new(
        application_id,
        geometry,
        nodes,
    ))
}

pub fn build_observation(observation: PlatformPerceptionObservation) -> PerceptionSnapshot {
    try_build(observation).unwrap()
}

pub fn try_build(
    observation: PlatformPerceptionObservation,
) -> Result<PerceptionSnapshot, trail_base::TrailError> {
    let request = PerceptionRequest::new(observation.application_id.clone())?;
    PerceptionSnapshotBuilder::build(observation, &request, provenance("snapshot", 1))
}

pub fn provenance(snapshot_id: &str, mutation_sequence: u64) -> PerceptionProvenance {
    PerceptionProvenance {
        snapshot_id: snapshot_id.to_owned(),
        device_id: DeviceId::new(DeviceNamespace::IosSimulator, "runtime-device").unwrap(),
        session_id: "session".to_owned(),
        generation: 1,
        mutation_sequence,
        captured_at_monotonic_nanoseconds: 1,
    }
}

/// A clock whose sleeps end at once, moving the time to what they waited for.
#[derive(Default)]
pub struct AdvancingClock(std::sync::atomic::AtomicU64);

impl AdvancingClock {
    pub fn advance(&self, to: u64) {
        self.0.fetch_max(to, std::sync::atomic::Ordering::SeqCst);
    }
}

#[async_trait::async_trait]
impl trail_base::RuntimeClock for AdvancingClock {
    fn now(&self) -> u64 {
        self.0.load(std::sync::atomic::Ordering::SeqCst)
    }

    async fn sleep_until(&self, deadline: u64) {
        self.advance(deadline);
    }
}

/// Hands out the scripted values in order and repeats the last one.
pub struct Script<T>(std::sync::Mutex<(Vec<T>, usize)>);

impl<T: Clone> Script<T> {
    pub fn new(values: impl IntoIterator<Item = T>) -> Self {
        Self(std::sync::Mutex::new((values.into_iter().collect(), 0)))
    }

    pub fn next(&self) -> T {
        let mut state = self.0.lock().unwrap();
        let index = state.1.min(state.0.len() - 1);
        state.1 += 1;
        state.0[index].clone()
    }
}
