//! Screen streams through the daemon application: the Session each one holds or watches, live
//! input, and what ends an opening.

mod support;

use std::sync::Arc;

use trail_base::{DeviceNamespace, TrailError, TrailErrorCode};
use trail_daemon_services::{
    DaemonCaptureKind, DaemonCapturePhase, ScreenStreamInteractiveCommand, SessionHoldReleaseReason,
};
use trail_runtime::InteractivePointerPhase::{Began, Cancelled, Ended, Moved};
use trail_runtime::{HardwareButton, HardwareButtonPhase, SessionClaimKind, SessionLifecycleState};
use trail_session::testing::{FakeSessionStage, FakeStageFault};
use trail_stream::ScreenStreamEvent;

use support::{Fixture, Subscription, chunk, frame, stale};

fn claims(fixture: &Fixture) -> Vec<SessionClaimKind> {
    fixture.session().claims.iter().map(|claim| claim.kind).collect()
}

#[tokio::test]
async fn a_mirror_holds_one_session_until_it_closes() {
    let subscription = Subscription::delivering([ScreenStreamEvent::Chunk(chunk(1))]);
    let fixture = Fixture::on(DeviceNamespace::IosSimulator, subscription);
    let stream = fixture.open("mirror", false).await.unwrap();
    assert!(!stream.is_watching());
    assert_eq!(stream.identity.session_id, fixture.session().session_id);

    assert_eq!(stream.next().await.unwrap(), Some(ScreenStreamEvent::Chunk(chunk(1))));
    stream.request_keyframe();
    assert_eq!(fixture.subscription.keyframe_requests(), 1);
    stream.ping().await.unwrap();

    let taken = fixture.open("mirror", false).await.unwrap_err();
    assert_eq!(taken.message, "A daemon connection is already bound to this identifier.");

    let release = stream.close(SessionHoldReleaseReason::ClientRequest).await;
    assert_eq!(release.reason, SessionHoldReleaseReason::ClientRequest);
    assert_eq!(release.generation, stream.identity.generation);
    // The first close is the only one.
    let again = stream.close(SessionHoldReleaseReason::Disconnected).await;
    assert_eq!(again.reason, SessionHoldReleaseReason::ClientRequest);
    assert_eq!(fixture.subscription.cancel_count(), 1);
    assert_eq!(stream.next().await.unwrap(), None);
    assert_eq!(fixture.session().refcount, 0);

    // Its identifier is free again.
    let next = fixture.open("mirror", false).await.unwrap();
    next.close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_watch_shows_the_holders_session_without_a_lease_and_refuses_input() {
    let fixture = Fixture::new();
    let holder = fixture.open("holder", false).await.unwrap();
    let watcher = fixture.open("watcher", true).await.unwrap();
    assert!(watcher.is_watching());
    assert_eq!(watcher.identity, holder.identity);
    let session = fixture.session();
    assert_eq!(session.refcount, 1, "the watcher owns nothing");
    assert_eq!(session.owners[0].operation, "screen.stream");

    let touch = watcher.perform_interactive_pointer(frame("watch", 1, &[(0, Began, 0.5)])).await.unwrap_err();
    assert_eq!(touch.code, TrailErrorCode::InputUnsupported);
    assert_eq!(touch.detail_value("reason"), Some("watch_only"));
    let home = watcher.perform_interactive_command(ScreenStreamInteractiveCommand::Home).await.unwrap_err();
    assert_eq!(home.code, TrailErrorCode::InputUnsupported);
    watcher.ping().await.unwrap();

    watcher.close(SessionHoldReleaseReason::ClientRequest).await;
    let after = fixture.session();
    assert_eq!((after.state, after.refcount), (SessionLifecycleState::Ready, 1));
    holder.close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_watch_waiting_for_a_session_opens_none_and_ends_with_the_daemon() {
    let fixture = Arc::new(Fixture::new());
    let waiting = tokio::spawn({
        let fixture = fixture.clone();
        async move { fixture.open("waiting", true).await.map(drop) }
    });
    tokio::task::yield_now().await;
    assert!(!waiting.is_finished());
    fixture.application.begin_shutdown().await;
    assert_eq!(waiting.await.unwrap().unwrap_err().code, TrailErrorCode::Cancelled);
    assert_eq!(fixture.adapter.create_count(), 0);
}

#[tokio::test]
async fn fingers_enter_and_leave_a_live_gesture_one_by_one_and_an_inconsistent_frame_is_refused() {
    let fixture = Fixture::new();
    let stream = fixture.open("fingers", false).await.unwrap();
    let send = |gesture, sequence, fingers: &[_]| {
        let event = frame(gesture, sequence, fingers);
        let stream = stream.clone();
        async move { stream.perform_interactive_pointer(event).await.map_err(|error| error.code) }
    };
    let refused = Err(TrailErrorCode::InvalidArgument);

    // One finger down, a second enters in the middle, the first lifts and the second goes on.
    assert_eq!(send("g1", 1, &[(0, Began, 0.2)]).await, Ok(()));
    assert_eq!(claims(&fixture), [SessionClaimKind::InteractiveInput]);
    assert_eq!(send("g1", 2, &[(0, Moved, 0.25), (1, Began, 0.7)]).await, Ok(()));
    assert_eq!(send("g1", 3, &[(0, Ended, 0.3), (1, Moved, 0.65)]).await, Ok(()));
    assert_eq!(send("g1", 4, &[(1, Moved, 0.6)]).await, Ok(()));
    assert_eq!(send("g1", 5, &[(1, Ended, 0.55)]).await, Ok(()));
    assert_eq!(fixture.touched().len(), 5);
    assert_eq!(claims(&fixture), []);

    // A new gesture reuses the freed ids. A frame that repeats `Began` for a finger already down
    // is refused and ends the gesture, whose fingers are cancelled.
    assert_eq!(send("g2", 1, &[(0, Began, 0.2), (1, Began, 0.8)]).await, Ok(()));
    assert_eq!(send("g2", 2, &[(0, Began, 0.2), (1, Moved, 0.8)]).await, refused);
    assert_eq!(fixture.last_touch(), frame("g2", 2, &[(0, Cancelled, 0.2), (1, Cancelled, 0.8)]));
    assert_eq!(claims(&fixture), []);

    // `Moved` for an id that is not down is refused.
    assert_eq!(send("g3", 1, &[(0, Began, 0.2)]).await, Ok(()));
    assert_eq!(send("g3", 2, &[(0, Moved, 0.2), (4, Moved, 0.5)]).await, refused);

    // A frame must list every finger still down.
    assert_eq!(send("g4", 1, &[(0, Began, 0.2), (1, Began, 0.8)]).await, Ok(()));
    assert_eq!(send("g4", 2, &[(1, Moved, 0.8)]).await, refused);

    // Sequence advances by exactly one.
    assert_eq!(send("g5", 1, &[(0, Began, 0.2)]).await, Ok(()));
    assert_eq!(send("g5", 3, &[(0, Ended, 0.2)]).await, refused);

    stream.close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_new_gesture_or_a_command_supersedes_one_its_client_abandoned() {
    let fixture = Fixture::new();
    let stream = fixture.open("abandoned", false).await.unwrap();
    for gesture in ["first", "second"] {
        stream.perform_interactive_pointer(frame(gesture, 1, &[(0, Began, 0.2)])).await.unwrap();
    }
    assert_eq!(claims(&fixture), [SessionClaimKind::InteractiveInput]);
    let named = |gesture: &str, phase| (gesture.to_owned(), phase);
    let superseded = [named("first", Began), named("first", Cancelled), named("second", Began)];
    assert_eq!(fixture.touched(), superseded);

    stream.perform_interactive_command(ScreenStreamInteractiveCommand::Home).await.unwrap();
    assert_eq!(claims(&fixture), []);
    assert_eq!(fixture.touched().last(), Some(&named("second", Cancelled)));

    // A gesture still held when the stream closes is cancelled too.
    stream.perform_interactive_pointer(frame("third", 1, &[(0, Began, 0.2)])).await.unwrap();
    stream.close(SessionHoldReleaseReason::Disconnected).await;
    assert_eq!(fixture.touched().last(), Some(&named("third", Cancelled)));
    assert_eq!(claims(&fixture), []);
    let late = stream.perform_interactive_pointer(frame("fourth", 1, &[(0, Began, 0.2)])).await.unwrap_err();
    assert_eq!(late.code, TrailErrorCode::ClaimConflict);
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_button_edge_does_not_end_a_touch_in_progress() {
    let fixture = Fixture::new();
    let stream = fixture.open("button", false).await.unwrap();
    stream.perform_interactive_pointer(frame("held", 1, &[(0, Began, 0.2)])).await.unwrap();
    let press = ScreenStreamInteractiveCommand::Button(HardwareButton::VolumeUp, HardwareButtonPhase::Down);
    let refused = stream.perform_interactive_command(press.clone()).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::ClaimConflict, "the touch holds the input");
    stream.perform_interactive_pointer(frame("held", 2, &[(0, Ended, 0.2)])).await.unwrap();
    // The fake has no buttons: the edge reaches it, fails, and leaves no claim behind.
    let unsupported = stream.perform_interactive_command(press).await.unwrap_err();
    assert_eq!(unsupported.code, TrailErrorCode::InputUnsupported);
    assert_eq!(claims(&fixture), []);
    stream.close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn a_client_that_leaves_while_its_stream_opens_leaves_nothing_behind() {
    let fixture = Arc::new(Fixture::new());
    let barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    barrier.close();
    let opening = tokio::spawn({
        let fixture = fixture.clone();
        async move { fixture.open("leaving", false).await.map(drop) }
    });
    barrier.wait_for_arrivals(1).await;
    assert!(fixture.application.terminate_pending_screen_stream_open("leaving"));
    // The device is still opening the stream: it runs to its end and is closed when it arrives.
    assert_eq!(fixture.subscription.cancel_count(), 0);
    barrier.open();
    let ended = opening.await.unwrap().unwrap_err();
    assert_eq!(ended.message, "The daemon stopped admission while opening the screen stream.");
    assert_eq!(fixture.subscription.cancel_count(), 1);
    assert!(!fixture.application.terminate_pending_screen_stream_open("leaving"));

    let session = fixture.session();
    assert_eq!((session.refcount, session.owners.len()), (0, 0));
    fixture.open("leaving", false).await.unwrap().close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn the_daemon_stops_only_after_a_stream_that_was_opening() {
    let fixture = Arc::new(Fixture::new());
    let barrier = fixture.adapter.barrier(FakeSessionStage::Stream);
    barrier.close();
    let opening = tokio::spawn({
        let fixture = fixture.clone();
        async move { fixture.open("late", false).await.map(drop) }
    });
    barrier.wait_for_arrivals(1).await;
    let shutdown = fixture.application.begin_shutdown();
    barrier.open();
    assert_eq!(opening.await.unwrap().unwrap_err().code, TrailErrorCode::DaemonUnavailable);
    shutdown.await;
    assert_eq!(fixture.adapter.active_session_count(), 0);
}

#[tokio::test]
async fn a_physical_iphone_reopens_through_the_usb_switch_its_first_capture_starts() {
    let fixture = Arc::new(Fixture::on(DeviceNamespace::IosDevice, Subscription::delivering([])));
    fixture.application.use_device(&fixture.device_id).await.unwrap();
    fixture.adapter.set_fault(Some(FakeStageFault::new(stale())), FakeSessionStage::Stream);
    let opening = tokio::spawn({
        let fixture = fixture.clone();
        async move { fixture.open("usb", false).await }
    });
    fixture.wait_out_a_pause().await;
    fixture.clock.wait_for_pending_sleeps(1).await;
    assert!(!opening.is_finished());
    fixture.adapter.set_fault(None, FakeSessionStage::Stream);
    fixture.wait_out_a_pause().await;
    let stream = opening.await.unwrap().unwrap();
    stream.close(SessionHoldReleaseReason::Disconnected).await;
    fixture.application.begin_shutdown().await;
}

#[tokio::test]
async fn cold_video_reserves_one_capture_and_releases_the_package_on_cancellation() {
    // Only the USB retry sleeps for this interval. A capture timeout can also park on the clock.
    const RETRY_NS: u64 = 250_000_000;
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    let fixture = Fixture::on(DeviceNamespace::IosDevice, Subscription::delivering([]));
    let app = &fixture.application;
    app.use_device(&fixture.device_id).await.unwrap();
    let owner = support::owner();
    let start = || {
        app.start_capture(
            &fixture.device_id,
            DaemonCaptureKind::Video,
            Some("com.example.app".into()),
            Some(true),
            &owner,
        )
    };
    let switch = TrailError::new(TrailErrorCode::DeviceNotReady, "Switching USB configurations.")
        .detail("reason", "cmio_usb_reconfiguration")
        .retryable(true);
    fixture.video.refuse([switch.clone(), switch]);
    let mut opening = Box::pin(start());
    tokio::select! {
        result = &mut opening => panic!("expected a pending USB switch, got {result:?}"),
        () = tokio::time::sleep(std::time::Duration::from_secs(5)) => panic!("missing USB retry"),
        () = fixture.clock.wait_for_sleep_until(RETRY_NS) => {}
    }
    assert_eq!(start().await.unwrap_err().code, TrailErrorCode::ClaimConflict);
    assert_eq!(fixture.capture_count(), 1);
    drop(opening);
    assert_eq!(fixture.capture_count(), 0);
    assert!(fixture.video.recordings().is_empty());

    let mut next = Box::pin(start());
    tokio::select! {
        result = &mut next => panic!("expected a pending USB switch, got {result:?}"),
        () = tokio::time::sleep(std::time::Duration::from_secs(5)) => panic!("missing USB retry"),
        () = fixture.clock.advance_to_sleep_until(RETRY_NS) => {}
    }
    let started = tokio::time::timeout(std::time::Duration::from_secs(5), next).await.unwrap().unwrap();
    assert_eq!(started.phase, DaemonCapturePhase::Recording);
    assert_eq!(fixture.video.recordings().len(), 1);
    assert_eq!(app.stop_capture(&started.manifest.id).await.unwrap().phase, DaemonCapturePhase::Ready);
    assert_eq!(fixture.capture_count(), 1);
    app.begin_shutdown().await;
}

#[tokio::test]
async fn the_usb_switch_has_a_limit_and_belongs_to_physical_iphones() {
    let physical = Arc::new(Fixture::on(DeviceNamespace::IosDevice, Subscription::delivering([])));
    physical.application.use_device(&physical.device_id).await.unwrap();
    physical.adapter.set_fault(Some(FakeStageFault::new(stale())), FakeSessionStage::Stream);
    let opening = tokio::spawn({
        let physical = physical.clone();
        async move { physical.open("usb", false).await }
    });
    // Eight seconds of a quarter each.
    for _ in 0..32 {
        physical.wait_out_a_pause().await;
    }
    assert_eq!(opening.await.unwrap().unwrap_err().code, TrailErrorCode::SessionStale);

    // Any other device answers at once: its clock never moves.
    let simulator = Fixture::new();
    simulator.adapter.set_fault(Some(FakeStageFault::new(stale())), FakeSessionStage::Stream);
    assert_eq!(simulator.open("simulator", false).await.unwrap_err().code, TrailErrorCode::SessionStale);
}
