use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

use trail_base::{TrailErrorCode, TrailResult};

use super::framebuffer_source::{FakeConnection, frame};
use crate::stream::*;
use crate::test_support::pixel_size;

/// Hands out one connection per `connect`, in order.
struct Backend(Mutex<VecDeque<Arc<FakeConnection>>>);

impl IosSimulatorFramebufferBackend for Backend {
    fn connect(&self, _: &str, _: &CallbackQueue) -> TrailResult<Arc<dyn IosSimulatorFramebufferBackendConnection>> {
        Ok(self.0.lock().unwrap().pop_front().expect("one more connection than the test expects"))
    }
}

fn reader(connections: &[Arc<FakeConnection>]) -> IosSimulatorFramebufferReader {
    let backend = Backend(Mutex::new(connections.iter().cloned().collect()));
    IosSimulatorFramebufferReader::with_backend("fixture", media_queue("framebuffer-reader-test"), Arc::new(backend))
}

/// The TV-out overlay, which answers next to the panel.
fn overlay() -> IosSimulatorFramebuffer {
    frame("overlay", 720, 480, 1)
}

#[test]
fn every_read_gives_the_surface_on_screen_now_and_nothing_is_registered() {
    let connection = FakeConnection::new(&[overlay(), frame("main", 1000, 2000, 1)]);
    let reader = reader(std::slice::from_ref(&connection));
    let first = reader.read(None).unwrap();
    assert_eq!((first.descriptor.identifier.as_str(), first.seed), ("main", 1));

    connection.emit(frame("main", 2000, 1000, 2));
    let turned = reader.read(None).unwrap();
    assert_eq!((turned.width, turned.height, turned.seed), (2000, 1000, 2));
    assert_eq!((connection.register_count(), connection.read_count(), connection.close_count()), (0, 1, 0));

    reader.close();
    reader.close();
    assert_eq!(connection.close_count(), 1);
}

#[test]
fn a_display_that_was_replaced_is_described_again_on_the_same_connection() {
    let connection = FakeConnection::new(&[frame("main", 1000, 2000, 1)]);
    let reader = reader(std::slice::from_ref(&connection));
    reader.read(None).unwrap();
    connection.replace_topology(&[frame("other", 2000, 1000, 2)]);
    assert_eq!(reader.read(None).unwrap().descriptor.identifier, "other");
    assert_eq!((connection.read_count(), connection.close_count()), (2, 0));
}

#[test]
fn an_overlay_that_outlives_the_panel_is_not_taken_for_the_screen() {
    let connection = FakeConnection::new(&[overlay(), frame("main", 1000, 2000, 1)]);
    let reader = reader(std::slice::from_ref(&connection));
    reader.read(None).unwrap();
    connection.replace_topology(&[overlay(), frame("other", 1000, 2000, 2)]);
    assert_eq!(reader.read(None).unwrap().descriptor.identifier, "other");
    assert_eq!((connection.read_count(), connection.close_count()), (2, 0));
}

#[test]
fn an_overlay_that_answers_alone_is_not_the_screen_of_a_device_that_showed_its_panel() {
    let (turning, turned) = (
        FakeConnection::new(&[overlay(), frame("main", 1000, 2000, 1)]),
        FakeConnection::new(&[overlay(), frame("main", 2000, 1000, 2)]),
    );
    let reader = reader(&[turning.clone(), turned]);
    reader.read(None).unwrap();
    turning.replace_topology(&[overlay()]);
    let error = reader.read(None).unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::DeviceChanged, true));
    assert_eq!(turning.close_count(), 1);
    assert_eq!(reader.read(None).unwrap().descriptor.identifier, "main");
}

#[test]
fn a_display_that_stopped_answering_is_left_and_the_next_read_connects_again() {
    let (gone, back) =
        (FakeConnection::new(&[frame("main", 1000, 2000, 1)]), FakeConnection::new(&[frame("main", 1000, 2000, 9)]));
    let reader = reader(&[gone.clone(), back.clone()]);
    reader.read(None).unwrap();
    gone.lose_frames();
    let error = reader.read(None).unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::DeviceChanged, true));
    assert_eq!(gone.close_count(), 1);
    assert_eq!(reader.read(None).unwrap().seed, 9);
    assert_eq!(back.close_count(), 0);
}

#[test]
fn a_panel_is_read_by_its_shape_and_one_that_is_missing_keeps_the_connection() {
    // iPhone Duo unfolded: the inner surface is upright while its native buffer is portrait.
    let connection = FakeConnection::new(&[frame("cover", 1398, 2034, 1), frame("inner", 2853, 2007, 1)]);
    let reader = reader(std::slice::from_ref(&connection));
    assert_eq!(reader.read(Some(pixel_size(1398, 2034))).unwrap().descriptor.identifier, "cover");
    assert_eq!(reader.read(Some(pixel_size(2006, 2852))).unwrap().descriptor.identifier, "inner");
    let error = reader.read(Some(pixel_size(1000, 2000))).unwrap_err();
    assert_eq!((error.code, error.retryable), (TrailErrorCode::DeviceChanged, true));
    assert_eq!(connection.close_count(), 0);
    assert_eq!(reader.read(None).unwrap().descriptor.identifier, "inner");
}

#[test]
fn a_guest_that_booted_without_its_display_is_said_to_need_a_restart() {
    let connection = FakeConnection::new(&[]);
    let error = reader(std::slice::from_ref(&connection)).read(None).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert_eq!(error.detail_value("cause"), Some("display_unavailable"));
    assert_eq!(connection.close_count(), 1);
}
