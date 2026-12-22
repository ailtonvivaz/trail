//! The VoiceOver switch, the capability, the key chords and the touch gesture.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, SystemTime};

use serde_json::json;
use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_device::{
    DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLedger, DeviceRestoreLifetime, DeviceRestoreProcess,
    InMemoryDeviceRestoreLedger,
};
use trail_ios_device_contracts::*;
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_runtime::{ConfirmableEffect, NormalizedPoint, ScreenReaderKind, ScreenReaderState};
use trail_tools::{ScreenReaderCommand, ScreenReaderOperation, ToolCapabilityStatus};

use super::screen_reader_fakes::{FakeMultiTouchSender, FakeVoiceOver, VoiceOverCall};
use super::{FakeChangeGuard, GuardEvent};
use crate::screen_reader::{
    IosDeviceMultiTouchSending, IosDeviceScreenReaderError, IosDeviceTouchPause, IosDeviceVoiceOverGestures,
    IosDeviceVoiceOverKeys,
};
use crate::{IosDeviceStateCapabilities, IosDeviceToolsProvider};

#[tokio::test]
async fn state_reads_voice_over() {
    let state = IosDeviceToolsProvider::read_screen_reader_state(&FakeVoiceOver::new(true)).await.unwrap();
    assert_eq!(state, ScreenReaderState::new(true, ScreenReaderKind::VoiceOver));
}

#[tokio::test]
async fn without_confirmation_nothing_changes_and_the_effect_is_the_toggle() {
    let voice_over = FakeVoiceOver::new(false);
    let guard = FakeChangeGuard::new(false);
    let result = IosDeviceToolsProvider::switch_screen_reader(true, &voice_over, &guard).await;
    let Err(IosDeviceCallError::Trail(error)) = result else { panic!("expected confirmation_required") };
    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("effect"), Some(&*ConfirmableEffect::SCREEN_READER_TOGGLE.raw_value));
    assert!(!voice_over.enabled());
    assert!(!voice_over.calls().contains(&VoiceOverCall::Set(true)));
    assert!(guard.events().is_empty());
}

#[tokio::test]
async fn confirmed_records_the_original_before_the_change_then_toggles_and_reads_back() {
    let voice_over = FakeVoiceOver::new(false);
    let guard = FakeChangeGuard::default();
    let state = IosDeviceToolsProvider::switch_screen_reader(true, &voice_over, &guard).await.unwrap();
    assert!(state.enabled);
    assert_eq!(
        guard.events(),
        [
            GuardEvent::Confirm(ConfirmableEffect::SCREEN_READER_TOGGLE),
            GuardEvent::Record(DeviceRestoreKey::SCREEN_READER_VOICE_OVER, json!({ "enabled": false })),
        ]
    );
    assert_eq!(voice_over.calls(), [VoiceOverCall::Read, VoiceOverCall::Set(true), VoiceOverCall::Read]);
}

#[tokio::test]
async fn already_in_the_asked_state_asks_records_and_changes_nothing() {
    let voice_over = FakeVoiceOver::new(true);
    let guard = FakeChangeGuard::default();
    let state = IosDeviceToolsProvider::switch_screen_reader(true, &voice_over, &guard).await.unwrap();
    assert!(state.enabled);
    assert!(guard.events().is_empty());
    assert_eq!(voice_over.calls(), [VoiceOverCall::Read]);
}

#[tokio::test]
async fn a_device_that_cannot_be_read_is_not_changed() {
    let voice_over = FakeVoiceOver::failing(false, IosDeviceServiceFailure::Unavailable("gone".into()));
    let guard = FakeChangeGuard::default();
    let result = IosDeviceToolsProvider::switch_screen_reader(true, &voice_over, &guard).await;
    assert!(matches!(result, Err(IosDeviceCallError::Service(_))));
    assert!(guard.events().is_empty());
    assert!(!voice_over.calls().contains(&VoiceOverCall::Set(true)));
}

#[test]
fn the_ledger_keeps_the_first_original_of_the_session() {
    let ledger = InMemoryDeviceRestoreLedger::new();
    let device_id = DeviceId::new(DeviceNamespace::IosDevice, "00008130-001C").unwrap();
    for original in [false, true] {
        let entry = DeviceRestoreEntry {
            key: DeviceRestoreKey::SCREEN_READER_VOICE_OVER,
            original: serde_json::to_vec(&IosDeviceVoiceOverRestore { enabled: original }).unwrap(),
            lifetime: DeviceRestoreLifetime::Session,
            owner: DeviceRestoreProcess::owner().to_owned(),
            session_id: "session".to_owned(),
            recorded_at: SystemTime::now().into(),
        };
        ledger.record(entry, &device_id).unwrap();
    }
    let entries = ledger.entries(&device_id).unwrap();
    assert_eq!(entries.len(), 1);
    let restore: IosDeviceVoiceOverRestore = serde_json::from_slice(&entries[0].original).unwrap();
    assert!(!restore.enabled);
}

#[test]
fn the_speech_stream_and_element_cursor_move_are_physical_unsupported() {
    for operation in [ScreenReaderOperation::SPEECH_STREAM, ScreenReaderOperation::CURSOR_MOVE] {
        let error = IosDeviceToolsProvider::screen_reader_unsupported(operation);
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("reason"), Some("physical_unsupported"));
        assert_eq!(error.detail_value("operation"), Some(operation));
    }
}

fn expected_ready(cursor_move: bool) -> HashSet<String> {
    let mut ready: HashSet<String> = [
        ScreenReaderOperation::STATE,
        ScreenReaderOperation::ENABLE,
        ScreenReaderOperation::DISABLE,
        ScreenReaderOperation::CURSOR_READ,
        ScreenReaderOperation::SPEECH_READ,
        ScreenReaderOperation::ANNOUNCEMENTS_READ,
    ]
    .map(str::to_owned)
    .into();
    if cursor_move {
        ready.insert(ScreenReaderOperation::CURSOR_MOVE.to_owned());
    }
    ready.extend(ScreenReaderCommand::ALL.iter().map(|command| ScreenReaderOperation::command(*command)));
    ready
}

#[test]
fn the_capability_is_degraded_with_only_the_speech_stream_unavailable() {
    let capability = IosDeviceStateCapabilities::screen_reader(true);
    assert_eq!(capability.status, ToolCapabilityStatus::Degraded);
    assert_eq!(capability.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()), Some("physical_unsupported"));
    let ready: HashSet<String> = capability
        .operations
        .iter()
        .filter(|operation| operation.status == ToolCapabilityStatus::Ready)
        .map(|operation| operation.id.clone())
        .collect();
    assert_eq!(ready, expected_ready(true));
    let unavailable: Vec<_> = capability
        .operations
        .iter()
        .filter(|operation| operation.status == ToolCapabilityStatus::Unavailable)
        .collect();
    assert_eq!(
        unavailable.iter().map(|operation| operation.id.as_str()).collect::<Vec<_>>(),
        [ScreenReaderOperation::SPEECH_STREAM]
    );
    assert!(unavailable.iter().all(|operation| {
        operation.diagnostic.as_ref().is_some_and(|diagnostic| diagnostic.code == "physical_unsupported")
    }));
}

#[test]
fn without_host_touch_the_point_cursor_move_is_unsupported_and_the_commands_stay_ready() {
    let capability = IosDeviceStateCapabilities::screen_reader(false);
    let cursor_move =
        capability.operations.iter().find(|operation| operation.id == ScreenReaderOperation::CURSOR_MOVE).unwrap();
    assert_eq!(cursor_move.status, ToolCapabilityStatus::Unavailable);
    assert_eq!(
        cursor_move.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some("physical_unsupported")
    );
    let ready: HashSet<String> = capability
        .operations
        .iter()
        .filter(|operation| operation.status == ToolCapabilityStatus::Ready)
        .map(|operation| operation.id.clone())
        .collect();
    assert_eq!(ready, expected_ready(false));
}

// Key chords

#[test]
fn every_command_has_a_chord_with_modifiers_first_and_one_key_last() {
    let modifier = |usage: &u16| (0xE0..=0xE7).contains(usage);
    for command in ScreenReaderCommand::ALL {
        let chord = IosDeviceVoiceOverKeys::chord(*command);
        assert!(!chord.is_empty());
        assert!(chord.len() <= 6);
        assert_eq!(chord.iter().collect::<HashSet<_>>().len(), chord.len());
        let modifiers = chord.iter().take_while(|usage| modifier(usage)).count();
        assert_eq!(chord.len() - modifiers, 1);
        assert!(chord.last().is_some_and(|usage| !modifier(usage)));
    }
}

#[test]
fn the_chords_match_the_hardware_table() {
    use ScreenReaderCommand as Command;
    let control = IosDeviceVoiceOverKeys::CONTROL;
    let shift = IosDeviceVoiceOverKeys::SHIFT;
    let option = IosDeviceVoiceOverKeys::OPTION;
    let command = IosDeviceVoiceOverKeys::COMMAND;
    let table: [(Command, Vec<u16>); 16] = [
        (Command::Next, vec![control, option, 0x4F]),
        (Command::Previous, vec![control, option, 0x50]),
        (Command::First, vec![control, option, 0x4A]),
        (Command::Last, vec![control, option, 0x4D]),
        (Command::Activate, vec![control, option, 0x2C]),
        (Command::LongPress, vec![control, option, shift, 0x10]),
        (Command::RotorNext, vec![control, option, command, 0x4F]),
        (Command::RotorPrevious, vec![control, option, command, 0x50]),
        (Command::RotorDown, vec![control, option, command, 0x51]),
        (Command::RotorUp, vec![control, option, command, 0x52]),
        (Command::Escape, vec![0x29]),
        (Command::MagicTap, vec![control, option, 0x2D]),
        (Command::ScrollUp, vec![option, 0x52]),
        (Command::ScrollDown, vec![option, 0x51]),
        (Command::ScrollLeft, vec![option, 0x50]),
        (Command::ScrollRight, vec![option, 0x4F]),
    ];
    assert_eq!(table.len(), Command::ALL.len());
    assert!(Command::ALL.iter().all(|command| table.iter().any(|(listed, _)| listed == command)));
    for (listed, chord) in table {
        assert_eq!(IosDeviceVoiceOverKeys::chord(listed), chord, "{}", listed.as_str());
    }
    assert_eq!(IosDeviceVoiceOverKeys::VOICE_OVER, [control, option]);
}

// Exploring a point

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn no_pause() -> IosDeviceTouchPause {
    Arc::new(|_| Box::pin(std::future::ready(())))
}

fn released(contacts: &[IosDeviceTouchContact]) -> Vec<IosDeviceTouchContact> {
    contacts.iter().map(|contact| IosDeviceTouchContact { touching: false, ..*contact }).collect()
}

#[test]
fn exploring_a_point_is_a_one_finger_tap() {
    let at = point(0.25, 0.75);
    let explore = IosDeviceVoiceOverGestures::frames_for_explore_point(at);
    assert_eq!(explore.len(), 2);
    assert_eq!(explore[0].hold, Duration::from_millis(30));
    assert_eq!(explore[1].hold, Duration::from_millis(30));
    let panel = IosDevicePanelPoint::normalized(at);
    assert_eq!(explore[0].contacts, [IosDeviceTouchContact { id: 2, touching: true, point: panel }]);
    assert_eq!(explore[1].contacts, [IosDeviceTouchContact { id: 2, touching: false, point: panel }]);
}

#[tokio::test]
async fn performing_sends_every_frame_and_pauses_by_each_hold() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(FakeMultiTouchSender::default());
    let recorded: Arc<Mutex<Vec<Duration>>> = Arc::default();
    let holds = recorded.clone();
    let pause: IosDeviceTouchPause = Arc::new(move |duration| {
        holds.lock().unwrap_or_else(PoisonError::into_inner).push(duration);
        Box::pin(std::future::ready(()))
    });
    IosDeviceVoiceOverGestures::perform(&frames, sender.clone(), &pause).await.unwrap();
    assert_eq!(sender.sent(), frames.iter().map(|frame| frame.contacts.clone()).collect::<Vec<_>>());
    assert_eq!(
        *recorded.lock().unwrap_or_else(PoisonError::into_inner),
        frames.iter().map(|frame| frame.hold).collect::<Vec<_>>()
    );
}

#[tokio::test]
async fn a_failure_mid_gesture_releases_the_active_contacts() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(FakeMultiTouchSender::failing(1, IosDeviceInputFailure::Unavailable("link dropped".into())));
    let result = IosDeviceVoiceOverGestures::perform(&frames, sender.clone(), &no_pause()).await;
    assert!(matches!(result, Err(IosDeviceScreenReaderError::Input(_))));
    assert_eq!(sender.sent().len(), 2);
    assert_eq!(sender.sent().last(), Some(&released(&frames[0].contacts)));
}

#[tokio::test]
async fn a_failure_on_the_first_frame_sends_no_release() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(FakeMultiTouchSender::failing(0, IosDeviceInputFailure::Unavailable("down".into())));
    let result = IosDeviceVoiceOverGestures::perform(&frames, sender.clone(), &no_pause()).await;
    assert!(matches!(result, Err(IosDeviceScreenReaderError::Input(_))));
    assert!(sender.sent().is_empty());
}

async fn wait_for_sends(sender: &FakeMultiTouchSender, count: usize) {
    tokio::time::timeout(Duration::from_secs(10), async {
        while sender.sent().len() < count {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    })
    .await
    .expect("the frame was not sent");
}

#[tokio::test]
async fn a_cancellation_during_a_pause_releases_the_active_contacts() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(FakeMultiTouchSender::default());
    let pause: IosDeviceTouchPause = Arc::new(|_| Box::pin(std::future::pending()));
    let gesture = tokio::spawn({
        let (frames, sender) = (frames.clone(), sender.clone());
        async move { IosDeviceVoiceOverGestures::perform(&frames, sender, &pause).await }
    });
    wait_for_sends(&sender, 1).await;
    gesture.abort();
    wait_for_sends(&sender, 2).await;
    assert_eq!(sender.sent(), [frames[0].contacts.clone(), released(&frames[0].contacts)]);
}

/// A send that never answers: the frame may be on the device already.
#[derive(Default)]
struct StalledTouchDown(FakeMultiTouchSender);

#[async_trait::async_trait]
impl IosDeviceMultiTouchSending for StalledTouchDown {
    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceScreenReaderError> {
        self.0.send_touch_contacts(contacts).await?;
        if contacts.iter().any(|contact| contact.touching) {
            std::future::pending::<()>().await;
        }
        Ok(())
    }
}

#[tokio::test]
async fn a_cancellation_during_the_touch_down_releases_its_contacts() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(StalledTouchDown::default());
    let gesture = tokio::spawn({
        let (frames, sender) = (frames.clone(), sender.clone());
        async move { IosDeviceVoiceOverGestures::perform(&frames, sender, &no_pause()).await }
    });
    wait_for_sends(&sender.0, 1).await;
    gesture.abort();
    wait_for_sends(&sender.0, 2).await;
    assert_eq!(sender.0.sent(), [frames[0].contacts.clone(), released(&frames[0].contacts)]);
}

#[tokio::test]
async fn a_failed_cleanup_release_does_not_mask_the_original_failure() {
    let frames = IosDeviceVoiceOverGestures::frames_for_explore_point(point(0.5, 0.5));
    let sender = Arc::new(
        FakeMultiTouchSender::failing(1, IosDeviceInputFailure::Timeout("ack timeout".into()))
            .failing_release(IosDeviceInputFailure::TunnelLost("gone".into())),
    );
    let result = IosDeviceVoiceOverGestures::perform(&frames, sender, &no_pause()).await;
    assert_eq!(result, Err(IosDeviceScreenReaderError::Input(IosDeviceInputFailure::Timeout("ack timeout".into()))));
}
