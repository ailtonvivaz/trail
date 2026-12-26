use std::sync::Arc;

use trail_runtime::{InteractivePointerContact, InteractivePointerEvent, InteractivePointerPhase};

use super::point;
use crate::indigo_message::patch_indigo_message;
use crate::touch_tracker::{Contact, IosSimulatorInteractiveTouchTracker as Tracker, Stage, Step};
use crate::touchscreens::{ReportContact, contacts_report_bytes};

use InteractivePointerPhase::{Began, Ended, Moved};

/// A tracker whose first finger always starts on an edge: the digitizer path while alone.
fn edge_tracker() -> Tracker {
    Tracker::new(false, Arc::new(|_| true))
}

fn frame(sequence: u64, contacts: &[(u8, InteractivePointerPhase, f64)]) -> InteractivePointerEvent {
    let contacts =
        contacts.iter().map(|&(id, phase, x)| InteractivePointerContact::new(id, phase, point(x, 0.5)).unwrap());
    InteractivePointerEvent::new("g", sequence, contacts.collect()).unwrap()
}

fn contact(id: u8, x: f64, touching: bool) -> Contact {
    Contact { id, point: point(x, 0.5), touching }
}

#[test]
fn one_finger_that_starts_on_an_edge_stays_on_the_digitizer_path_from_down_to_up() {
    let mut tracker = edge_tracker();
    let down = tracker.advance(&frame(1, &[(0, Began, 0.3)]));
    let moved = tracker.advance(&frame(2, &[(0, Moved, 0.4)]));
    let up = tracker.advance(&frame(3, &[(0, Ended, 0.4)]));
    assert_eq!(down, [Step::Single(point(0.3, 0.5), Stage::Down)]);
    assert_eq!(moved, [Step::Single(point(0.4, 0.5), Stage::Move)]);
    assert_eq!(up, [Step::Single(point(0.4, 0.5), Stage::Up)]);
    assert!(tracker.active().is_empty());
    assert!(!tracker.is_multi_contact());
}

#[test]
fn a_finger_entering_mid_gesture_lifts_the_single_finger_and_puts_both_down_on_0x09() {
    let mut tracker = edge_tracker();
    tracker.advance(&frame(1, &[(0, Began, 0.3)]));
    let steps = tracker.advance(&frame(2, &[(0, Moved, 0.31), (1, Began, 0.7)]));
    assert_eq!(
        steps,
        [
            Step::Single(point(0.31, 0.5), Stage::Up),
            Step::Contacts(vec![contact(0, 0.31, true), contact(1, 0.7, true)]),
        ]
    );
    assert!(tracker.is_multi_contact());
    assert_eq!(tracker.active().iter().map(|c| c.id).collect::<Vec<_>>(), [0, 1]);
}

#[test]
fn a_finger_leaving_is_reported_untouched_once_the_other_keeps_going_on_0x09() {
    let mut tracker = edge_tracker();
    tracker.advance(&frame(1, &[(0, Began, 0.3), (1, Began, 0.7)]));
    let leave = tracker.advance(&frame(2, &[(0, Moved, 0.31), (1, Ended, 0.7)]));
    let alone = tracker.advance(&frame(3, &[(0, Moved, 0.32)]));
    let end = tracker.advance(&frame(4, &[(0, Ended, 0.32)]));
    assert_eq!(leave, [Step::Contacts(vec![contact(0, 0.31, true), contact(1, 0.7, false)])]);
    assert_eq!(alone, [Step::Contacts(vec![contact(0, 0.32, true)])]);
    assert_eq!(end, [Step::Contacts(vec![contact(0, 0.32, false)])]);
    assert!(tracker.active().is_empty());
}

#[test]
fn releasing_a_cut_gesture_lifts_what_is_down_on_the_wire_it_is_on() {
    let mut single = edge_tracker();
    single.advance(&frame(1, &[(0, Began, 0.3)]));
    assert_eq!(single.release(), [Step::Single(point(0.3, 0.5), Stage::Up)]);

    let mut multi = edge_tracker();
    multi.advance(&frame(1, &[(2, Began, 0.3), (5, Began, 0.7)]));
    assert_eq!(multi.release(), [Step::Contacts(vec![contact(2, 0.3, false), contact(5, 0.7, false)])]);
    assert!(edge_tracker().release().is_empty());
}

#[test]
fn a_first_finger_away_from_every_edge_is_on_0x09_from_its_first_frame() {
    let mut tracker = Tracker::new(false, Arc::new(|_| false));
    let down = tracker.advance(&frame(1, &[(0, Began, 0.3)]));
    let pinch = tracker.advance(&frame(2, &[(0, Moved, 0.31), (1, Began, 0.7)]));
    assert_eq!(down, [Step::Contacts(vec![contact(0, 0.3, true)])]);
    assert_eq!(pinch, [Step::Contacts(vec![contact(0, 0.31, true), contact(1, 0.7, true)])]);
    assert!(tracker.is_multi_contact());
}

// VoiceOver ignores a finger at rest on 0x09: no tap would focus and no double tap activate.
#[test]
fn with_voice_over_on_a_first_finger_stays_on_the_digitizer() {
    let mut tracker = Tracker::new(true, Arc::new(|_| false));
    let down = tracker.advance(&frame(1, &[(0, Began, 0.3)]));
    let up = tracker.advance(&frame(2, &[(0, Ended, 0.3)]));
    assert_eq!(down, [Step::Single(point(0.3, 0.5), Stage::Down)]);
    assert_eq!(up, [Step::Single(point(0.3, 0.5), Stage::Up)]);
    assert!(!tracker.is_multi_contact());
}

#[test]
fn each_contact_carries_its_own_id_and_touch_flag_a_lifted_finger_is_the_bare_id() {
    let bytes = contacts_report_bytes(
        &[
            ReportContact { id: 1, x: 0.0, y: 1.0, touching: true },
            ReportContact { id: 4, x: 1.0, y: 0.0, touching: false },
        ],
        0x0102_0304_0506,
    );
    assert_eq!(bytes.len(), 58);
    assert_eq!(bytes[..3], [0x09, 2, 0x05]);
    assert_eq!(bytes[3], 0xC1);
    assert_eq!(bytes[4..8], [0, 0, 0xFF, 0xFF]);
    assert_eq!(bytes[8], 4);
    assert_eq!(bytes[9..13], [0xFF, 0xFF, 0, 0]);
    assert_eq!(bytes[40..42], [1, 4]);
    assert_eq!(bytes[44..50], [0x06, 0x05, 0x04, 0x03, 0x02, 0x01]);
}

#[test]
fn an_indigo_message_is_retargeted_at_the_offsets_its_length_holds() {
    let mut long = vec![0xAA_u8; 0x110];
    patch_indigo_message(&mut long, 0x4000_0001);
    assert_eq!(long[0x6c..0x70], [1, 0, 0, 0x40]);
    assert_eq!(long[0x10c..0x110], [1, 0, 0, 0x40]);
    assert_eq!([long[0x3a], long[0x3b], long[0xda], long[0xdb]], [0; 4]);

    let mut short = vec![0xAA_u8; 0xc0];
    patch_indigo_message(&mut short, 0x32);
    assert_eq!(short[0x6c..0x70], [0x32, 0, 0, 0]);
    assert_eq!(short.iter().filter(|byte| **byte != 0xAA).count(), 6);
}
