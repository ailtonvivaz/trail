//! Whose stream the device's media server runs.

use std::collections::HashSet;
use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceDisplayGeometry, IosDeviceMediaFailure, IosDeviceMediaStatus, IosDeviceMediaStream, IosDeviceMirrorError,
    IosDeviceStreamEvent,
};
use trail_runtime::SessionComponentFailure;
use trail_stream::{PlatformScreenStreamSubscription, ScreenStreamTerminal};
use uuid::Uuid;

use super::fakes::*;
use crate::screen_stream_hub::{IosDeviceScreenStreamHub, IosDeviceScreenStreamHubOptions};

const GRACE: u64 = 750_000_000;

#[tokio::test]
async fn another_clients_stream_does_not_stop_the_mirror_from_opening_and_is_never_touched() {
    let rig = rig();
    rig.generation.list(true, true, &[Some(&Uuid::new_v4().to_string())]);
    let first = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().opened_sessions.len(), 1, "the device moves the video to the newest");
    assert!(rig.generation.media().stopped_sessions.is_empty(), "theirs is never stopped");
    first.cancel();

    // A stream whose owner the device did not name, or an answer too unfamiliar to tell: same.
    rig.generation.list(true, true, &[None]);
    let second = rig.hub.open_screen_stream().await.unwrap();
    second.cancel();
    rig.generation.list(true, false, &[]);
    let third = rig.hub.open_screen_stream().await.unwrap();
    third.cancel();
    assert!(rig.generation.media().stopped_sessions.is_empty());
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn an_orphan_of_ours_is_stopped_by_name_then_the_mirror_opens_and_the_marker_is_struck() {
    let rig = rig();
    let orphan = Uuid::new_v4();
    rig.marker.add(orphan);
    rig.generation.list(true, true, &[Some(&orphan.to_string())]);

    let subscription = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().stopped_sessions, vec![orphan]);
    assert_eq!(rig.generation.media().opened_sessions.len(), 1);
    assert!(!rig.marker.ids().contains(&orphan.to_string()));
    subscription.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn our_orphan_is_stopped_by_name_beside_another_clients_stream_which_is_left_alone() {
    let rig = rig();
    let orphan = Uuid::new_v4();
    rig.marker.add(orphan);
    let foreign = Uuid::new_v4().to_string();
    rig.generation.list(true, true, &[Some(&orphan.to_string()), Some(&foreign)]);
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().stopped_sessions, vec![orphan], "only the orphan was named");
    assert_eq!(rig.generation.media().opened_sessions.len(), 1);
    subscription.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn an_orphan_the_device_will_not_stop_alone_is_left_to_its_timeout() {
    let rig = rig();
    let orphan = Uuid::new_v4();
    rig.marker.add(orphan);
    rig.generation.list(true, true, &[Some(&orphan.to_string())]);
    rig.generation.media().stop_failure = Some(IosDeviceMediaFailure::Kept("others run".to_owned()));
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().opened_sessions.len(), 1);
    assert!(rig.marker.ids().contains(&orphan.to_string()), "still ours until a stop is confirmed");
    subscription.cancel();
    rig.hub.shutdown().await;
}

/// A mirror showing its first keyframe, so frames are counted from here.
async fn streaming(rig: &Rig) -> Arc<dyn PlatformScreenStreamSubscription> {
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(1, true));
    next_chunk(&subscription).await;
    subscription
}

/// Stalls, then lets the grace pass on the fake clock and waits for the check's decision.
async fn stall_and_decide(rig: &Rig, frames_during_grace: Vec<IosDeviceStreamEvent>) {
    rig.generation.emit(IosDeviceStreamEvent::Stalled("no video datagram for 1.5 s".to_owned()));
    rig.clock.wait_for_pending_sleeps(1).await;
    for event in frames_during_grace {
        rig.generation.emit(event);
    }
    rig.clock.advance_by(GRACE);
    rig.hub.takeover_check_finished().await;
}

async fn terminal_of(subscription: &Arc<dyn PlatformScreenStreamSubscription>) -> Option<ScreenStreamTerminal> {
    loop {
        match subscription.next().await {
            Ok(Some(_)) => {}
            Ok(None) => return None,
            Err(terminal) => return Some(terminal),
        }
    }
}

#[tokio::test]
async fn a_stall_with_no_frame_and_another_clients_stream_pauses_the_mirror() {
    let rig = rig();
    let subscription = streaming(&rig).await;
    rig.generation.list(true, true, &[Some(&Uuid::new_v4().to_string())]);

    stall_and_decide(&rig, Vec::new()).await;

    // A subscriber failure, not the producer's: the Session and its input stay. Not retryable:
    // reopening on its own would fight the other client.
    let taken = ScreenStreamTerminal::subscriber_failure(IosDeviceMirrorError::taken(&device_id()));
    assert_eq!(terminal_of(&subscription).await, Some(taken));
    assert_eq!(rig.generation.stream().close_count(), 1, "ours is stopped, freeing the microphone");
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn opening_again_after_the_screen_was_taken_starts_a_new_session() {
    let rig = rig();
    let _subscription = streaming(&rig).await;
    rig.generation.list(true, true, &[Some(&Uuid::new_v4().to_string())]);
    stall_and_decide(&rig, Vec::new()).await;

    let again = rig.hub.open_screen_stream().await.unwrap();

    assert_eq!(rig.generation.media().opened_sessions.len(), 2);
    again.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_stall_the_device_answers_with_a_frame_keeps_the_mirror() {
    let rig = rig();
    let subscription = streaming(&rig).await;
    rig.generation.list(true, true, &[Some(&Uuid::new_v4().to_string())]);

    stall_and_decide(&rig, vec![access_unit(2, true)]).await;

    assert_eq!(rig.generation.stream().close_count(), 0);
    rig.generation.emit(access_unit(3, false));
    next_chunk(&subscription).await;
    subscription.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_silent_stall_with_no_other_client_keeps_waiting() {
    let rig = rig();
    let subscription = streaming(&rig).await;

    stall_and_decide(&rig, Vec::new()).await;

    assert_eq!(rig.generation.stream().close_count(), 0);
    subscription.cancel();
    rig.hub.shutdown().await;
}

#[test]
fn whose_stream_the_media_server_runs() {
    let ours = HashSet::from(["ours".to_owned()]);
    let cases: [(&[Option<&str>], bool); 4] = [
        (&[], false),
        (&[Some("ours")], false),
        (&[Some("ours"), Some("theirs")], true),
        // An unnamed stream is never ours.
        (&[None], true),
    ];
    for (listed, expected) in cases {
        let status = IosDeviceMediaStatus {
            running: !listed.is_empty(),
            listed: true,
            streams: listed.iter().map(|id| IosDeviceMediaStream::new(*id, None, None)).collect(),
        };
        assert_eq!(IosDeviceScreenStreamHub::another_client_streams(&status, &ours), expected, "{listed:?}");
    }
}

#[tokio::test]
async fn a_marked_session_the_device_no_longer_lists_is_struck_without_a_stop() {
    let rig = rig();
    let gone = Uuid::new_v4();
    rig.marker.add(gone);
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    assert!(rig.generation.media().stopped_sessions.is_empty());
    assert!(!rig.marker.ids().contains(&gone.to_string()));
    subscription.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn open_failures_map_to_stable_reasons_and_only_a_refusal_strikes_the_marker() {
    let disconnected = PhysicalDeviceDiagnostic::DeviceDisconnected.as_str();
    let cases = [
        (IosDeviceMediaFailure::Refused("no".to_owned()), "media_stream_refused", false),
        (IosDeviceMediaFailure::TunnelLost("gone".to_owned()), disconnected, true),
        (IosDeviceMediaFailure::Unavailable("link".to_owned()), "service_link_lost", true),
        (IosDeviceMediaFailure::Timeout("slow".to_owned()), "media_stream_open_failed", true),
    ];
    for (failure, expected, still_marked) in cases {
        let rig = rig();
        rig.generation.media().open_failure = Some(failure);
        let error = rig.hub.open_screen_stream().await.err().expect("the stream does not open");
        // Only a lost connection retires the Session.
        let lost = expected == disconnected;
        let code = if lost { TrailErrorCode::DeviceNotReady } else { TrailErrorCode::CapabilityUnavailable };
        assert_eq!(error.code, code);
        assert_eq!(reason(&error), Some(expected));
        assert_eq!(error.is_generation_intact(), !lost);
        // A start cut off may have reached the device: its session stays marked for cleanup.
        assert_eq!(!rig.marker.ids().is_empty(), still_marked);
    }
}

#[tokio::test]
async fn a_screen_size_the_device_does_not_give_stops_the_open_before_the_media_server() {
    let generation = FakeGeneration::new();
    generation.media().display.height_pixels = None;
    let reader = generation.clone();
    let hub = IosDeviceScreenStreamHub::new(
        generation.clone(),
        device_id(),
        Arc::new(trail_ios_device_contracts::IosDeviceMediaMarker::new(None, UDID)),
        Arc::new(move || {
            let generation = reader.clone();
            reading(async move { IosDeviceDisplayGeometry::resolve(&*generation, &device_id()).await })
        }),
        IosDeviceScreenStreamHubOptions::default(),
    );
    let error = hub.open_screen_stream().await.err().expect("the stream does not open without a screen size");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(reason(&error), Some("screen_size_unavailable"));
    assert!(generation.media().opened_sessions.is_empty());
}

#[tokio::test]
async fn the_status_read_failing_is_a_retryable_not_ready_not_a_guess() {
    let lost = rig();
    lost.generation.media().status_failure = Some(IosDeviceMediaFailure::TunnelLost("tunnel".to_owned()));
    let error = lost.hub.open_screen_stream().await.err().expect("the stream does not open");
    assert_eq!(reason(&error), Some(PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()));
    assert!(!error.is_generation_intact());
    assert!(lost.generation.media().opened_sessions.is_empty());

    // A dropped link with the tunnel alive leaves the Session.
    let alive = rig();
    alive.generation.media().status_failure = Some(IosDeviceMediaFailure::Unavailable("link".to_owned()));
    let error = alive.hub.open_screen_stream().await.err().expect("the stream does not open");
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(reason(&error), Some("service_link_lost"));
    assert!(error.is_generation_intact());
}
