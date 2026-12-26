//! What every look at an Android screen costs, over recorded Runner replies: decoding the reply,
//! building the snapshot with its identities, its fingerprint, comparing two and finding an element.

use crate::samples::measure;
use std::path::Path;
use std::time::Duration;
use trail_android_runner::AndroidRunnerPrivateProtocol;
use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{
    ElementQuery, ElementQueryFields, ElementQueryResolver, PerceptionProvenance, PerceptionRequest,
    PerceptionSnapshot, PerceptionSnapshotBuilder, PlatformPerceptionObservation, Selection, SemanticFingerprint,
    SemanticTransitionShape,
};

pub fn run(fixtures: &Path, budget: Duration) -> Result<(), String> {
    let request = PerceptionRequest::new("com.example.app").map_err(|error| error.to_string())?;
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Bench").map_err(|error| error.to_string())?;
    let decode = |body: &[u8]| -> Result<PlatformPerceptionObservation, String> {
        AndroidRunnerPrivateProtocol::perception_observation(body, &request, "request-1", "runner-1")
            .map_err(|error| error.to_string())
    };
    let build = |observation: PlatformPerceptionObservation| -> Result<PerceptionSnapshot, String> {
        let provenance = PerceptionProvenance {
            snapshot_id: "snapshot-1".into(),
            device_id: device_id.clone(),
            session_id: "session-1".into(),
            generation: 1,
            mutation_sequence: 0,
            captured_at_monotonic_nanoseconds: 1,
        };
        PerceptionSnapshotBuilder::build(observation, &request, provenance).map_err(|error| error.to_string())
    };
    let fingerprint = |snapshot: &PerceptionSnapshot| {
        SemanticFingerprint::snapshot(&snapshot.application_id, &snapshot.geometry, &snapshot.elements)
    };
    for nodes in [40, 1_000, 10_000] {
        let read = |suffix: &str| {
            let path = fixtures.join(format!("perception-{nodes}{suffix}.json"));
            std::fs::read(&path).map_err(|error| format!("{}: {error}", path.display()))
        };
        let body = read("")?;
        let observation = decode(&body)?;
        let snapshot = build(observation.clone())?;
        let next = build(decode(&read("-next")?)?)?;
        let last =
            snapshot.elements.iter().rev().find_map(|element| element.label.clone()).ok_or("no labelled element")?;
        let query = ElementQuery::new(ElementQueryFields { label: Some(last), ..Default::default() })
            .map_err(|error| error.to_string())?;
        let found = match ElementQueryResolver::select(&query, &snapshot) {
            Selection::Found { position, .. } => snapshot.elements[position].element_id.clone(),
            _ => "none".into(),
        };
        let shape = SemanticTransitionShape::between(&snapshot, &next);
        let shape = format!("{} {:?} {}", shape.structural, shape.maximum_displacement, shape.moved_count);

        measure("decode", nodes, &observation.nodes.len().to_string(), budget, || decode(&body));
        // The snapshot takes the nodes over instead of copying them, so the copy is not part of it.
        measure_with_input("build", nodes, &snapshot.semantic_fingerprint, budget, || observation.clone(), build);
        measure("fingerprint", nodes, &fingerprint(&snapshot), budget, || fingerprint(&snapshot));
        measure("diff", nodes, &shape, budget, || SemanticTransitionShape::between(&snapshot, &next));
        measure("query", nodes, &found, budget, || ElementQueryResolver::select(&query, &snapshot));
    }
    Ok(())
}

fn measure_with_input<I, O>(
    workload: &str,
    nodes: usize,
    check: &str,
    budget: Duration,
    input: impl Fn() -> I,
    body: impl Fn(I) -> O,
) {
    let mut samples = crate::samples::Samples::default();
    let started = std::time::Instant::now();
    while samples.len() < 23 || (started.elapsed() < budget && samples.len() < 200_000) {
        let value = input();
        let began = std::time::Instant::now();
        std::hint::black_box(body(value));
        samples.push(began.elapsed());
    }
    samples.report(workload, nodes, check);
}
