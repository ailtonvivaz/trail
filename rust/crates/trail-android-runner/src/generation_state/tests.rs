use std::sync::{Arc, Mutex};

use trail_base::{DeviceId, DeviceNamespace};
use trail_runtime::{GenerationToken, SessionTeardownReport};

use super::*;
use crate::test_support::lock;

type Serials = Arc<Mutex<Vec<Option<String>>>>;

fn token(ordinal: u64) -> GenerationToken {
    GenerationToken {
        daemon_boot_id: "daemon-1".into(),
        device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").expect("device id"),
        boot_identity: "12345678-1234-4234-8234-123456789abc".into(),
        ordinal,
        session_id: format!("session-{ordinal}"),
    }
}

fn report(proven: bool) -> SessionTeardownReport {
    SessionTeardownReport::new(proven, Vec::new())
}

fn teardown(proven: bool) -> AndroidRunnerTeardown {
    Arc::new(move || Box::pin(async move { report(proven) }))
}

fn recovery(proven: bool, serials: &Serials) -> AndroidRunnerRecovery {
    let serials = serials.clone();
    Arc::new(move |serial| {
        lock(&serials).push(serial);
        Box::pin(async move { report(proven) })
    })
}

/// Reserves a generation whose teardown failed to prove the Runner gone.
fn reserve_leftover(state: &AndroidRunnerGenerationState, proven: bool, serials: &Serials) -> GenerationToken {
    let leftover = token(1);
    state.reserve(&leftover).expect("reserved");
    assert!(state.attach_teardown(teardown(false), recovery(proven, serials), &leftover));
    state.mark_teardown_unproven(&leftover);
    leftover
}

async fn reserve_next(state: &AndroidRunnerGenerationState) -> TrailResult<()> {
    state.reserve_recovering(&token(2), Some("emulator-5554".into())).await
}

fn recovered_over(serials: &Serials) -> Vec<Option<String>> {
    lock(serials).clone()
}

#[tokio::test]
async fn a_leftover_reservation_proven_gone_is_replaced() {
    let state = AndroidRunnerGenerationState::new("Android Emulator");
    let serials = Serials::default();
    let leftover = reserve_leftover(&state, true, &serials);
    reserve_next(&state).await.expect("replaced");
    assert_eq!(recovered_over(&serials), [Some("emulator-5554".into())]);
    // The new generation owns the device; the leftover can no longer attach to it.
    assert!(!state.attach_teardown(teardown(true), recovery(true, &serials), &leftover));
    assert!(state.attach_teardown(teardown(true), recovery(true, &serials), &token(2)));
}

#[tokio::test]
async fn a_leftover_reservation_that_may_still_run_keeps_refusing() {
    let state = AndroidRunnerGenerationState::new("Android Emulator");
    let serials = Serials::default();
    reserve_leftover(&state, false, &serials);
    reserve_next(&state).await.expect_err("refused");
    assert_eq!(recovered_over(&serials), [Some("emulator-5554".into())]);
}

#[tokio::test]
async fn a_live_generation_is_never_recovered_from_under_its_session() {
    let state = AndroidRunnerGenerationState::new("Android Emulator");
    let serials = Serials::default();
    state.reserve(&token(1)).expect("reserved");
    state.attach_teardown(teardown(true), recovery(true, &serials), &token(1));
    reserve_next(&state).await.expect_err("refused");
    assert!(recovered_over(&serials).is_empty());
}

#[tokio::test]
async fn a_generation_still_being_set_up_is_never_recovered() {
    let state = AndroidRunnerGenerationState::new("Android Emulator");
    state.reserve(&token(1)).expect("reserved");
    reserve_next(&state).await.expect_err("refused");
}
