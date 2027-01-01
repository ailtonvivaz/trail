use std::time::Duration;

use bytes::Bytes;
use trail_base::TrailErrorCode;
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{IosDeviceMediaFailure, IosDevicePixelSize, IosDeviceStreamEvent};
use trail_runtime::ScreenOrientation;
use trail_stream::{ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamFormat, ScreenStreamTerminalDisposition};

use super::fakes::*;
use crate::screen_stream_hub::IosDeviceScreenStreamHub;

#[tokio::test]
async fn the_device_stream_opens_with_the_first_subscriber_and_closes_confirmed_with_the_last_one() {
    let rig = rig();
    assert!(rig.generation.media().opened_sessions.is_empty());

    let first = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().opened_sessions.len(), 1);
    let stream = rig.generation.stream();
    assert_eq!(stream.keyframe_requests(), 1);
    // Marked from before the stream is asked for until its stop is confirmed.
    let session = rig.generation.media().opened_sessions[0].to_string();
    assert_eq!(rig.marker.ids().into_iter().collect::<Vec<_>>(), vec![session]);

    let second = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().opened_sessions.len(), 1, "one device stream serves every subscriber");

    first.cancel();
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(stream.close_count(), 0, "a subscriber is still watching");

    second.cancel();
    wait_until(|| stream.close_count() == 1).await;
    assert_eq!(stream.close_count(), 1);
    wait_until(|| rig.marker.ids().is_empty()).await;
    assert!(rig.marker.ids().is_empty());
    assert!(rig.generation.media().status.streams.is_empty());

    // Visible again: a new stream, a new session id.
    let third = rig.hub.open_screen_stream().await.unwrap();
    let opened = rig.generation.media().opened_sessions.clone();
    assert_eq!(opened.len(), 2);
    assert_ne!(opened[0], opened[1]);
    third.cancel();
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn shutdown_ends_the_subscribers_and_stops_the_device_stream_before_it_reports_absence() {
    let rig = rig();
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();

    let report = rig.hub.shutdown().await;
    assert!(report.resource_absence_proven);
    assert_eq!(stream.close_count(), 1);
    assert!(rig.marker.ids().is_empty());
    assert_eq!(subscription.next().await, Ok(None));
    assert!(rig.hub.open_screen_stream().await.is_err());
}

#[tokio::test]
async fn a_stop_the_device_did_not_confirm_is_reported_and_stays_marked_for_the_next_open() {
    let rig = rig();
    let _subscription = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();
    stream.fail_close(IosDeviceMediaFailure::Timeout("no answer".to_owned()));

    let report = rig.hub.shutdown().await;
    assert!(!report.resource_absence_proven);
    assert_eq!(report.failures.len(), 1);
    assert_eq!(rig.marker.ids().into_iter().collect::<Vec<_>>(), vec![stream.session_id.to_string()]);
}

#[tokio::test]
async fn a_configuration_chunk_comes_before_the_keyframe_and_the_deltas_with_the_visible_geometry() {
    let rig = rig();
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(1, true));
    rig.generation.emit(access_unit(2, false));

    let configuration = next_chunk(&subscription).await;
    let keyframe = next_chunk(&subscription).await;
    let delta = next_chunk(&subscription).await;
    assert_eq!(configuration.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(configuration.codec, ScreenStreamCodec::Hevc);
    assert_eq!(configuration.format, ScreenStreamFormat::Avcc);
    assert_eq!(configuration.payload, Bytes::from(vec![7]));
    assert_eq!(configuration.geometry, screen_geometry());
    assert_eq!(configuration.geometry.orientation, ScreenOrientation::Portrait);
    assert_eq!(keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(keyframe.payload, unit_payload(1));
    assert_eq!(delta.kind, ScreenStreamChunkKind::Delta);
    assert!(configuration.epoch == keyframe.epoch && keyframe.epoch == delta.epoch);
    assert!(configuration.sequence < keyframe.sequence && keyframe.sequence < delta.sequence);
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn frames_before_the_first_parameter_sets_are_dropped_not_decoded_blind() {
    let rig = rig();
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(access_unit(1, true));
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(2, true));

    assert_eq!(next_chunk(&subscription).await.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(next_chunk(&subscription).await.payload, unit_payload(2));
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_late_subscriber_gets_the_configuration_with_the_next_keyframe_never_a_delta_before_it() {
    let rig = rig();
    let first = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(1, true));
    next_chunk(&first).await;
    next_chunk(&first).await;
    let stream = rig.generation.stream();
    let requests_before = stream.keyframe_requests();
    // Past the retry interval, so the new subscriber's request is not coalesced.
    rig.clock.advance_to(IosDeviceScreenStreamHub::KEYFRAME_RETRY_NANOSECONDS + 1);

    let late = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(stream.keyframe_requests(), requests_before + 1, "a keyframe is requested for the new subscriber");
    rig.generation.emit(access_unit(2, false));
    rig.generation.emit(access_unit(3, true));

    let configuration = next_chunk(&late).await;
    let keyframe = next_chunk(&late).await;
    assert_eq!(configuration.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(configuration.payload, Bytes::from(vec![7]));
    assert_eq!(keyframe.kind, ScreenStreamChunkKind::Keyframe);
    assert_eq!(keyframe.payload, unit_payload(3));
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_parameter_set_change_gives_a_new_configuration_and_a_new_picture_size_a_new_epoch() {
    let rig = rig();
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(1, true));
    let first = next_chunk(&subscription).await;
    next_chunk(&subscription).await;

    // Same picture, other parameter sets: new configuration, same epoch.
    rig.generation.emit(parameter_sets(8));
    rig.generation.emit(access_unit(2, true));
    let second = next_chunk(&subscription).await;
    next_chunk(&subscription).await;
    assert_eq!(second.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(second.payload, Bytes::from(vec![8]));
    assert_eq!(second.epoch, first.epoch);

    // The picture changed (the phone rotated): new geometry, new epoch.
    rig.generation.emit(sized_parameter_sets(9, IosDevicePixelSize { width: 2622, height: 1206 }));
    rig.generation.emit(access_unit(3, true));
    let third = next_chunk(&subscription).await;
    next_chunk(&subscription).await;
    assert_eq!(third.payload, Bytes::from(vec![9]));
    assert!(third.epoch > second.epoch);
    // The geometry is the screen's, not the encoded picture's.
    assert_eq!(third.geometry, screen_geometry());
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn the_configuration_and_keyframe_the_open_already_delivered_are_kept() {
    let rig = rig();
    rig.generation.media().events_on_open = vec![parameter_sets(7), access_unit(1, true)];
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.stream().keyframe_requests(), 0, "nothing to ask for: the keyframe is queued");

    assert_eq!(next_chunk(&subscription).await.kind, ScreenStreamChunkKind::Configuration);
    assert_eq!(next_chunk(&subscription).await.kind, ScreenStreamChunkKind::Keyframe);
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_keyframe_request_nobody_answered_is_sent_again_after_its_deadline() {
    let rig = rig();
    let _subscription = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();
    assert_eq!(stream.keyframe_requests(), 1);

    // Parameter sets changed and only deltas flow: a keyframe is wanted, one is already on its way.
    rig.generation.emit(parameter_sets(7));
    rig.generation.emit(access_unit(1, false));
    assert_eq!(stream.keyframe_requests(), 1, "inside the deadline the request is not repeated");

    rig.clock.advance_to(IosDeviceScreenStreamHub::KEYFRAME_RETRY_NANOSECONDS + 1);
    rig.generation.emit(access_unit(2, false));
    assert_eq!(stream.keyframe_requests(), 2, "the lost request is sent again");

    // A keyframe clears the wait: the next request goes out at once.
    rig.generation.emit(access_unit(3, true));
    rig.generation.emit(parameter_sets(8));
    rig.generation.emit(access_unit(4, false));
    assert_eq!(stream.keyframe_requests(), 3);
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn while_a_subscriber_waits_for_its_keyframe_deltas_reask_the_device_after_the_deadline() {
    let rig = rig();
    // The device ignores the open's first request (its encoder is starting) and sends only deltas.
    rig.generation.media().events_on_open = vec![parameter_sets(7)];
    let _subscription = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();

    rig.generation.emit(access_unit(1, false));
    let first = stream.keyframe_requests();
    assert!(first >= 1, "a waiting subscriber gets a request on the way");
    rig.generation.emit(access_unit(2, false));
    assert_eq!(stream.keyframe_requests(), first, "inside the deadline the request is not repeated");
    rig.clock.advance_to(IosDeviceScreenStreamHub::KEYFRAME_RETRY_NANOSECONDS + 1);
    rig.generation.emit(access_unit(3, false));
    assert_eq!(stream.keyframe_requests(), first + 1, "the subscriber still waits: the hub asks again");
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_viewer_that_resubscribes_within_the_linger_keeps_the_same_device_stream() {
    let rig = rig_with(Duration::from_millis(200));
    let first = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();
    first.cancel();
    let second = rig.hub.open_screen_stream().await.unwrap();
    assert!(std::sync::Arc::ptr_eq(&rig.generation.stream(), &stream), "no stop and start on the iPhone");
    assert_eq!(stream.close_count(), 0);

    second.cancel();
    wait_until(|| stream.close_count() == 1).await;
    assert_eq!(stream.close_count(), 1, "the media session is freed once nobody watches");
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn resubscribing_during_the_idle_linger_cancels_the_earlier_linger() {
    let rig = rig_with(Duration::from_millis(120));
    let first = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();
    first.cancel();

    // A second subscriber opens and closes just before the first linger's deadline. A first linger
    // left running would fire in the gap after it and close the device stream early.
    tokio::time::sleep(Duration::from_millis(60)).await;
    let second = rig.hub.open_screen_stream().await.unwrap();
    assert_eq!(rig.generation.media().opened_sessions.len(), 1);
    tokio::time::sleep(Duration::from_millis(45)).await;
    second.cancel();

    // Past the first linger's deadline, well before the second's.
    tokio::time::sleep(Duration::from_millis(40)).await;
    assert_eq!(stream.close_count(), 0, "the stale linger must not stop the stream early");

    wait_until(|| stream.close_count() == 1).await;
    assert_eq!(stream.close_count(), 1);
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn a_stalled_stream_asks_for_a_keyframe_again() {
    let rig = rig();
    let _subscription = rig.hub.open_screen_stream().await.unwrap();
    let stream = rig.generation.stream();
    let before = stream.keyframe_requests();
    rig.generation.emit(IosDeviceStreamEvent::Stalled("no video datagram for 4 s".to_owned()));
    assert_eq!(stream.keyframe_requests(), before + 1);
    rig.hub.shutdown().await;
}

#[tokio::test]
async fn an_ended_stream_is_a_producer_failure_the_device_disconnected() {
    let rig = rig();
    let subscription = rig.hub.open_screen_stream().await.unwrap();
    rig.generation.emit(IosDeviceStreamEvent::Ended("tunnel closed".to_owned()));

    let terminal = loop {
        match subscription.next().await {
            Ok(Some(_)) => {}
            Ok(None) => panic!("the subscription ended without a failure"),
            Err(terminal) => break terminal,
        }
    };
    assert_eq!(terminal.disposition, ScreenStreamTerminalDisposition::ProducerFailure);
    assert_eq!(terminal.error.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(reason(&terminal.error), Some(PhysicalDeviceDiagnostic::DeviceDisconnected.as_str()));
    assert!(rig.hub.open_screen_stream().await.is_err());
    let stream = rig.generation.stream();
    wait_until(|| stream.close_count() == 1).await;
    assert_eq!(stream.close_count(), 1, "the session is stopped on the device even after the stream ended");
    rig.hub.shutdown().await;
}

#[derive(Default)]
struct RecordedPcm {
    expected: std::sync::atomic::AtomicBool,
    blocks: std::sync::Mutex<Vec<trail_screen_recording::ScreenAudioPcmBlock>>,
}

#[async_trait::async_trait]
impl trail_screen_recording::ScreenVideoSoundTrack for RecordedPcm {
    fn expect_pcm(&self) {
        self.expected.store(true, std::sync::atomic::Ordering::SeqCst);
    }

    fn append_pcm(&self, block: trail_screen_recording::ScreenAudioPcmBlock) {
        self.blocks.lock().unwrap().push(block);
    }

    async fn finish(&self, _: u64) -> trail_runtime::ScreenVideoSound {
        unreachable!("the recorder owns the file")
    }
}

#[tokio::test]
async fn cmio_recordings_take_the_sound_already_in_the_usb_stream() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    use crate::{IosDeviceAudioSource, IosDeviceScreenStreamHubOptions};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use trail_ios_device_contracts::{IosDeviceGeneration, IosDeviceMediaMarker};
    use trail_screen_recording::{ScreenAudioPcmBlock, ScreenAudioSampleFormat};

    let generation = FakeGeneration::new();
    let opening = generation.clone();
    let heard = Arc::new(Mutex::new(Vec::new()));
    let playing = heard.clone();
    let muted = Arc::new(AtomicBool::new(false));
    let silent = muted.clone();
    let hub = IosDeviceScreenStreamHub::new(
        generation.clone(),
        device_id(),
        Arc::new(IosDeviceMediaMarker::new(None, UDID)),
        Arc::new(|| reading(async { Ok(screen_geometry()) })),
        IosDeviceScreenStreamHubOptions {
            cmio_stream_opener: Some(Arc::new(move |events| {
                let opening = opening.clone();
                Box::pin(async move { opening.open_stream(uuid::Uuid::nil(), Duration::ZERO, events).await })
            })),
            cmio_monitor: Some(Arc::new(move |_| {
                let (heard, muted) = (playing.clone(), silent.clone());
                Arc::new(move |pcm| {
                    if !muted.load(Ordering::SeqCst) {
                        heard.lock().unwrap().push(pcm.to_vec());
                    }
                })
            })),
            ..Default::default()
        },
    );
    let send = |value, host_nanoseconds| {
        generation.emit(IosDeviceStreamEvent::Pcm { data: Bytes::from(vec![value, 0, value, 0]), host_nanoseconds })
    };
    let mirror = hub.open_screen_stream().await.unwrap();
    send(1, 1_000_000_000);
    let video = hub.open_screen_stream().await.unwrap();
    assert!(IosDeviceAudioSource::for_recording(hub.clone(), UDID, false).is_none());
    assert_eq!(generation.media().opened_sessions, vec![uuid::Uuid::nil()]);
    let source =
        IosDeviceAudioSource::for_recording(hub.clone(), UDID, true).expect("USB recording has a sound source");
    let track = Arc::new(RecordedPcm::default());
    source.attach(track.clone());
    send(2, 1_100_000_000);
    muted.store(true, Ordering::SeqCst);
    send(3, 1_420_000_000);
    source.stop().await;
    video.cancel();
    hub.close_stream_if_idle_now().await;
    assert_eq!(generation.stream().close_count(), 0);
    muted.store(false, Ordering::SeqCst);
    send(4, 1_430_000_000);
    source.stop().await;
    mirror.cancel();
    // The phone stays silent until the USB capture closes, even with no viewers.
    wait_until(|| generation.stream().close_count() == 1).await;
    send(5, 1_440_000_000);
    assert_eq!(generation.stream().close_count(), 1);
    assert_eq!(*heard.lock().unwrap(), vec![vec![1, 0, 1, 0], vec![2, 0, 2, 0], vec![4, 0, 4, 0]]);
    assert!(track.expected.load(Ordering::SeqCst));
    let block = |value, host_nanoseconds| ScreenAudioPcmBlock {
        samples: Bytes::from(vec![value, 0, value, 0]),
        host_nanoseconds,
        format: ScreenAudioSampleFormat::Int16,
        sample_rate: 48_000,
        channels: 2,
    };
    assert_eq!(*track.blocks.lock().unwrap(), vec![block(2, 1_100_000_000), block(3, 1_420_000_000)]);
}

#[tokio::test]
async fn display_service_never_opens_a_usb_sound_monitor() {
    use std::sync::Arc;
    use trail_ios_device_contracts::IosDeviceMediaMarker;
    let hub = IosDeviceScreenStreamHub::new(
        FakeGeneration::new(),
        device_id(),
        Arc::new(IosDeviceMediaMarker::new(None, UDID)),
        Arc::new(|| reading(async { Ok(screen_geometry()) })),
        crate::IosDeviceScreenStreamHubOptions {
            cmio_monitor: Some(Arc::new(|_| panic!("the phone already plays its own sound"))),
            ..Default::default()
        },
    );
    let mirror = hub.open_screen_stream().await.unwrap();
    mirror.cancel();
    hub.shutdown().await;
}
