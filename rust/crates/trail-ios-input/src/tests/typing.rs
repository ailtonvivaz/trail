use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{RuntimeClock, TrailError, TrailErrorCode, TrailResult};
use trail_ios_shared::{IosFieldEditor, IosFocusMiss};
use trail_runtime::{PerformedTouch, PhysicalInputAction};

use crate::{
    IosDirectedTyping, IosDirectedTypingDevice, IosDirectedTypingTiming, IosSimulatorFieldAtPoint,
    IosSimulatorFieldIdentity,
};

const FIELD: IosSimulatorFieldIdentity = IosSimulatorFieldIdentity { process_id: 42, object_id: 1 };
const OTHER: IosSimulatorFieldIdentity = IosSimulatorFieldIdentity { process_id: 42, object_id: 2 };

#[derive(Default)]
struct SteppingClock(AtomicU64);

#[async_trait]
impl RuntimeClock for SteppingClock {
    fn now(&self) -> u64 {
        self.0.load(Ordering::SeqCst)
    }

    async fn sleep_until(&self, deadline: u64) {
        self.0.store(deadline, Ordering::SeqCst);
    }
}

/// What the device saw, in order, with focus answered from a script.
#[derive(Default)]
struct Device {
    focus_answers: Vec<Option<IosSimulatorFieldIdentity>>,
    taps: usize,
    reads: usize,
    /// What the hit-test at the field's point saw: neither editing nor focused.
    unfocused_at_point: bool,
    sent: Vec<PhysicalInputAction>,
    fail_sending: bool,
    /// Reads after the tap that fail before focus is answered.
    fail_reads: usize,
}

impl Device {
    fn new(focus: &[Option<IosSimulatorFieldIdentity>]) -> Self {
        Self { focus_answers: focus.to_vec(), ..Self::default() }
    }

    async fn run(&mut self, text: &str, replacing: bool) -> TrailResult<Vec<PerformedTouch>> {
        let timing = IosDirectedTypingTiming {
            clock: Arc::new(SteppingClock::default()),
            deadline: Duration::from_nanos(1_000),
            poll: Duration::from_nanos(100),
        };
        let field = IosSimulatorFieldAtPoint { identity: FIELD, unfocused: self.unfocused_at_point };
        IosDirectedTyping::perform(text, replacing, field, self, &timing).await
    }
}

#[async_trait]
impl IosDirectedTypingDevice for Device {
    async fn focused(&mut self) -> TrailResult<Result<IosSimulatorFieldIdentity, IosFocusMiss>> {
        self.reads += 1;
        if self.taps > 0 && self.fail_reads > 0 {
            self.fail_reads -= 1;
            return Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, "stale tree"));
        }
        let answer = if self.focus_answers.len() > 1 {
            self.focus_answers.remove(0)
        } else {
            self.focus_answers.first().copied().flatten()
        };
        Ok(answer.ok_or(IosFocusMiss::NoFocusHolder))
    }

    async fn focus(&mut self) -> TrailResult<Vec<PerformedTouch>> {
        self.taps += 1;
        Ok(Vec::new())
    }

    async fn send(&mut self, action: PhysicalInputAction) -> TrailResult<()> {
        if self.fail_sending {
            return Err(TrailError::new(TrailErrorCode::Internal, "HID down"));
        }
        self.sent.push(action);
        Ok(())
    }
}

fn typed(text: &str) -> PhysicalInputAction {
    PhysicalInputAction::TypeFocused { text: text.to_owned() }
}

/// The whole text, selected and deleted by keys before the new text: what a `fill` sends.
fn clear_keys() -> Vec<PhysicalInputAction> {
    vec![IosDirectedTyping::caret_to_end(), IosDirectedTyping::select_to_start(), IosDirectedTyping::delete_selection()]
}

fn cleared_then(text: &str) -> Vec<PhysicalInputAction> {
    let mut keys = clear_keys();
    keys.push(typed(text));
    keys
}

#[tokio::test]
async fn a_fill_into_a_focused_field_clears_it_by_keys_then_types_without_a_tap() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.run("ab", true).await.unwrap();
    assert_eq!(device.taps, 0);
    assert_eq!(device.sent, cleared_then("ab"));
}

#[tokio::test]
async fn a_fill_into_a_field_without_focus_taps_it_then_clears_and_types() {
    let mut device = Device::new(&[Some(OTHER), None, Some(FIELD)]);
    device.run("ab", true).await.unwrap();
    assert_eq!(device.taps, 1);
    assert_eq!(device.sent, cleared_then("ab"));
}

#[tokio::test]
async fn a_clear_only_clears() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.run("", true).await.unwrap();
    assert_eq!(device.sent, clear_keys());
}

#[tokio::test]
async fn a_fill_sends_no_key_when_focus_stays_on_another_field() {
    let mut device = Device::new(&[Some(OTHER)]);
    assert!(device.run("ab", true).await.is_err());
    assert!(device.sent.is_empty());
}

#[tokio::test]
async fn a_fill_that_fails_once_the_clear_went_out_is_an_unknown_outcome() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.fail_sending = true;
    let error = device.run("ab", true).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}

#[tokio::test]
async fn a_field_that_already_holds_focus_is_typed_into_at_its_caret_without_a_tap() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.run("ab", false).await.unwrap();
    assert_eq!(device.taps, 0);
    assert_eq!(device.sent, [typed("ab")]);
}

#[tokio::test]
async fn a_field_without_focus_is_tapped_then_typed_into_at_the_end() {
    let mut device = Device::new(&[Some(OTHER), None, Some(OTHER), Some(FIELD)]);
    device.run("ab", false).await.unwrap();
    assert_eq!(device.taps, 1);
    assert_eq!(device.sent, [IosDirectedTyping::caret_to_end(), typed("ab")]);
}

#[tokio::test]
async fn a_field_the_hit_test_saw_without_focus_is_tapped_without_reading_focus_first() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.unfocused_at_point = true;
    device.run("ab", false).await.unwrap();
    assert_eq!(device.taps, 1);
    // Only the read that proves focus arrived after the tap.
    assert_eq!(device.reads, 1);
    assert_eq!(device.sent, [IosDirectedTyping::caret_to_end(), typed("ab")]);
}

#[tokio::test]
async fn a_field_the_hit_test_did_not_see_without_focus_reads_focus_before_any_tap() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.run("ab", false).await.unwrap();
    assert_eq!(device.taps, 0);
    assert_eq!(device.reads, 1);
    assert_eq!(device.sent, [typed("ab")]);
}

#[tokio::test]
async fn a_read_that_fails_while_focus_arrives_is_read_again() {
    let mut device = Device::new(&[None, Some(FIELD)]);
    device.fail_reads = 2;
    device.run("ab", false).await.unwrap();
    assert_eq!(device.taps, 1);
    assert_eq!(device.sent, [IosDirectedTyping::caret_to_end(), typed("ab")]);
}

#[tokio::test]
async fn no_key_is_sent_when_focus_stays_on_another_field() {
    // Keys sent now would reach the other field.
    let mut device = Device::new(&[Some(OTHER)]);
    let error = device.run("ab", false).await.unwrap_err();
    assert_eq!(error, IosFieldEditor::unidentified_because(Some(IosFocusMiss::ObjectChanged)));
    assert_eq!(device.taps, 1);
    assert!(device.sent.is_empty());
}

#[tokio::test]
async fn the_refusal_names_why_focus_was_never_proven() {
    let mut device = Device::new(&[None]);
    let error = device.run("ab", false).await.unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("focus_not_acquired"));
    assert_eq!(error.detail_value("cause"), Some("no_focus_holder"));
    assert!(device.sent.is_empty());
}

#[tokio::test]
async fn a_key_that_fails_after_focus_was_proven_is_an_unknown_outcome() {
    let mut device = Device::new(&[Some(FIELD)]);
    device.fail_sending = true;
    let error = device.run("ab", false).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}
