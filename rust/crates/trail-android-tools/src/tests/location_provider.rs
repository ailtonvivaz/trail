use std::sync::Arc;
use std::time::Duration;

use trail_base::{Buffering, TrailErrorCode, event_stream};
use trail_location::{
    LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationSessionAccess, LocationToolProvider,
};
use trail_tools::{ToolCapabilityStatus, ToolSessionContext};

use super::support::{BOOT, FakeAdb, FakeControl, OTHER_BOOT, Session, provider, provider_with, toolbox};

#[test]
fn discovery_reports_set_and_readback_ready_and_clear_unavailable() {
    let location = provider(FakeAdb::new()).location_capability();

    assert_eq!(location.status, ToolCapabilityStatus::Degraded);
    let operations: Vec<_> = location
        .operations
        .iter()
        .map(|operation| {
            (
                operation.id.as_str(),
                operation.status,
                operation.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
            )
        })
        .collect();
    assert_eq!(
        operations,
        [
            ("clear", ToolCapabilityStatus::Unavailable, Some("android_location_clear_unavailable")),
            ("current", ToolCapabilityStatus::Ready, None),
            ("set", ToolCapabilityStatus::Ready, None),
        ]
    );
}

fn location_access(session: &Session) -> Arc<dyn LocationSessionAccess> {
    Arc::new(ToolSessionContext::new(session.handle.access()))
}

#[tokio::test]
async fn an_emulator_without_a_control_endpoint_fails_with_the_reason_and_no_console_fallback() {
    let adb = FakeAdb::new();
    let session = Session::open().await;
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    let error = provider(adb.clone()).set_location(coordinates, &location_access(&session)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some("emulator_control_endpoint_unavailable"));
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"geo".to_owned())));
}

#[tokio::test]
async fn clear_is_typed_unavailable_without_touching_adb() {
    let adb = FakeAdb::new();
    let session = Session::open().await;

    let error = provider(adb.clone()).clear_location(&location_access(&session)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("capability"), Some("location"));
    assert_eq!(error.detail_value("operation"), Some("clear"));
    assert!(adb.arguments().is_empty());
}

#[tokio::test]
async fn an_unknown_applied_location_is_typed_unavailable_without_touching_adb() {
    let adb = FakeAdb::new();
    let session = Session::open().await;
    let toolbox = toolbox(provider(adb.clone()));

    let error = toolbox.current_location(session.handle.access()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("operation"), Some("current"));
    assert_eq!(error.detail_value("state"), Some("unknown"));
    assert!(adb.arguments().is_empty());
}

fn applied(coordinates: LocationCoordinates, revision: u64) -> LocationAppliedState {
    LocationAppliedState::Set { coordinates, provenance: LocationAppliedProvenance::Direct, revision, place: None }
}

#[tokio::test]
async fn set_goes_through_the_emulators_grpc_gps() {
    let adb = FakeAdb::new();
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let toolbox = toolbox(provider_with(adb.clone(), Some(control.clone())));
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();
    let access = session.handle.access();

    toolbox.set_location(coordinates, None, LocationAppliedProvenance::Direct, access).await.unwrap();
    let readback = toolbox.current_location(access).await.unwrap();

    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"geo".to_owned())));
    assert_eq!(*control.gps_sets.lock().unwrap(), [(-23.55, -46.63)]);
    assert_eq!(readback.state, applied(coordinates, 1));
}

#[tokio::test]
async fn a_trail_boot_reports_its_own_fix_even_one_changed_outside_trail() {
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let toolbox = toolbox(provider_with(FakeAdb::new(), Some(control.clone())));
    let rio = LocationCoordinates::new(-22.9068, -43.1729).unwrap();
    let access = session.handle.access();

    toolbox.set_location(rio, None, LocationAppliedProvenance::Direct, access).await.unwrap();
    assert_eq!(toolbox.current_location(access).await.unwrap().state, applied(rio, 1));

    *control.fix.lock().unwrap() = (-23.5505, -46.6333);
    let moved = toolbox.current_location(access).await.unwrap();

    assert_eq!(moved.state, applied(LocationCoordinates::new(-23.5505, -46.6333).unwrap(), 0));
}

#[tokio::test]
async fn a_reboot_during_a_location_change_fails_the_boot_fence() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let session = Session::open().await;
    let provider = provider_with(adb, Some(Arc::new(FakeControl::default())));
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    let error = provider.set_location(coordinates, &location_access(&session)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
}

/// The guest's first fix after a boot is the factory position: the first location waits until the
/// guest moved from it, and the next ones do not wait.
#[tokio::test]
async fn the_first_location_of_a_boot_waits_for_the_guest() {
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let (moved, changes) = event_stream(Buffering::Unbounded);
    let (_never, unopened) = event_stream(Buffering::Unbounded);
    session.runner.location_changes.lock().unwrap().extend([unopened, changes]);
    let provider = Arc::new(provider_with(FakeAdb::new(), Some(control.clone())));
    let access = location_access(&session);
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    let first = tokio::spawn({
        let (provider, access) = (provider.clone(), access.clone());
        async move { provider.set_location(coordinates, &access).await }
    });
    while control.gps_sets.lock().unwrap().is_empty() {
        tokio::task::yield_now().await;
    }
    assert!(!first.is_finished());
    moved.send(());
    first.await.unwrap().unwrap();

    provider.set_location(coordinates, &access).await.unwrap();

    assert_eq!(control.gps_sets.lock().unwrap().len(), 2);
    assert_eq!(session.runner.location_changes.lock().unwrap().len(), 1);
}

/// The guest's first fix already is the asked point, so it signals nothing: the point moves a
/// little, comes back, and ends where it was asked.
#[tokio::test(start_paused = true)]
async fn a_guest_already_at_the_first_location_is_moved_and_brought_back() {
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let (moved, changes) = event_stream(Buffering::Unbounded);
    session.runner.location_changes.lock().unwrap().push(changes);
    let provider = provider_with(FakeAdb::new(), Some(control.clone()));
    let access = location_access(&session);
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    let guest = async {
        for sets in 2..=3 {
            while control.gps_sets.lock().unwrap().len() < sets {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            moved.send(());
        }
    };
    let (set, ()) = tokio::join!(provider.set_location(coordinates, &access), guest);
    set.unwrap();

    let sets = control.gps_sets.lock().unwrap().clone();
    assert_eq!(sets, [(-23.55, -46.63), (-23.55 + 0.000_02, -46.63), (-23.55, -46.63)]);
}

/// A guest that takes longer than a step to signal always does it with the point somewhere else.
#[tokio::test(start_paused = true)]
async fn a_slow_guest_confirms_the_first_location() {
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let (moved, changes) = event_stream(Buffering::Unbounded);
    session.runner.location_changes.lock().unwrap().push(changes);
    let provider = provider_with(FakeAdb::new(), Some(control.clone()));
    let access = location_access(&session);
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();
    let started = tokio::time::Instant::now();

    let guest = async {
        tokio::time::sleep(Duration::from_secs(2)).await;
        moved.send(());
        std::future::pending::<()>().await
    };
    tokio::select! {
        set = provider.set_location(coordinates, &access) => set.unwrap(),
        () = guest => unreachable!(),
    }

    assert!(started.elapsed() < Duration::from_secs(6));
    assert_eq!(*control.fix.lock().unwrap(), (-23.55, -46.63));
}

/// The guest never answers: the command ends within its limit, at the asked point.
#[tokio::test(start_paused = true)]
async fn a_silent_guest_ends_the_wait_at_the_asked_location() {
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let (_silent, changes) = event_stream(Buffering::Unbounded);
    session.runner.location_changes.lock().unwrap().push(changes);
    let provider = provider_with(FakeAdb::new(), Some(control.clone()));
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();
    let started = tokio::time::Instant::now();

    provider.set_location(coordinates, &location_access(&session)).await.unwrap();

    assert!(started.elapsed() < Duration::from_secs(31));
    assert_eq!(*control.fix.lock().unwrap(), (-23.55, -46.63));
}

/// The signal ended (the Runner went away): the location is set, and the next one asks again.
#[tokio::test]
async fn a_guest_signal_that_ends_does_not_fail_the_location() {
    let session = Session::open().await;
    let streams = [(); 2].map(|()| event_stream(Buffering::Unbounded).1);
    session.runner.location_changes.lock().unwrap().extend(streams);
    let provider = provider_with(FakeAdb::new(), Some(Arc::new(FakeControl::default())));
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    for _ in 0..2 {
        provider.set_location(coordinates, &location_access(&session)).await.unwrap();
    }

    assert!(session.runner.location_changes.lock().unwrap().is_empty());
}
