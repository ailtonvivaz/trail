//! VoiceOver, its senders and the reader of its log, in memory.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_base::{Buffering, EventSender, EventStream, event_stream};
use trail_ios_device_accessibility::IosDeviceVoiceOverSpeechFailure;
use trail_ios_device_contracts::*;
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_ios_shared::{
    VoiceOverAnnouncement, VoiceOverCursor, VoiceOverFrame, VoiceOverPhrase, VoiceOverSpeechReading,
};

use crate::screen_reader::{
    IosDeviceKeyChordSending, IosDeviceMultiTouchSending, IosDeviceScreenReaderError, IosDeviceScreenReaderTiming,
    IosDeviceVoiceOverControlling, IosDeviceVoiceOverSpeechReading,
};

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(super) const FAST_TIMING: IosDeviceScreenReaderTiming = IosDeviceScreenReaderTiming {
    quiet: Duration::from_millis(30),
    wait: Duration::from_millis(400),
    navigating_wait: Duration::from_millis(800),
};

pub(super) fn timing(quiet: u64, wait: u64) -> IosDeviceScreenReaderTiming {
    IosDeviceScreenReaderTiming {
        quiet: Duration::from_millis(quiet),
        wait: Duration::from_millis(wait),
        navigating_wait: Duration::from_millis(wait),
    }
}

fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

pub(super) fn cursor(x: f64, y: f64, width: f64, height: f64) -> VoiceOverCursor {
    labeled_cursor(x, y, width, height, "Row")
}

pub(super) fn labeled_cursor(x: f64, y: f64, width: f64, height: f64, label: &str) -> VoiceOverCursor {
    VoiceOverCursor {
        label: Some(label.to_owned()),
        frame: VoiceOverFrame { x, y, width, height },
        bundle_id: Some("com.example.app".to_owned()),
        time: at(100),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum VoiceOverCall {
    Read,
    Set(bool),
}

pub(super) struct FakeVoiceOver {
    state: Mutex<(bool, Vec<VoiceOverCall>)>,
    failure: Option<IosDeviceServiceFailure>,
}

impl FakeVoiceOver {
    pub fn new(enabled: bool) -> Self {
        Self { state: Mutex::new((enabled, Vec::new())), failure: None }
    }

    pub fn failing(enabled: bool, failure: IosDeviceServiceFailure) -> Self {
        Self { failure: Some(failure), ..Self::new(enabled) }
    }

    pub fn calls(&self) -> Vec<VoiceOverCall> {
        locked(&self.state).1.clone()
    }

    pub fn enabled(&self) -> bool {
        locked(&self.state).0
    }
}

#[async_trait]
impl IosDeviceVoiceOverControlling for FakeVoiceOver {
    async fn is_enabled(&self) -> Result<bool, IosDeviceCallError> {
        let mut state = locked(&self.state);
        state.1.push(VoiceOverCall::Read);
        match &self.failure {
            Some(failure) => Err(failure.clone().into()),
            None => Ok(state.0),
        }
    }

    async fn set_enabled(&self, enabled: bool) -> Result<(), IosDeviceCallError> {
        let mut state = locked(&self.state);
        state.1.push(VoiceOverCall::Set(enabled));
        state.0 = enabled;
        Ok(())
    }
}

pub(super) struct FakeMultiTouchSender {
    state: Mutex<(Vec<Vec<IosDeviceTouchContact>>, bool)>,
    fail_at_index: Option<usize>,
    failure: IosDeviceInputFailure,
    fail_release_with: Option<IosDeviceInputFailure>,
}

impl Default for FakeMultiTouchSender {
    fn default() -> Self {
        Self {
            state: Mutex::default(),
            fail_at_index: None,
            failure: IosDeviceInputFailure::Unavailable("link dropped".into()),
            fail_release_with: None,
        }
    }
}

impl FakeMultiTouchSender {
    pub fn failing(index: usize, failure: IosDeviceInputFailure) -> Self {
        Self { fail_at_index: Some(index), failure, ..Self::default() }
    }

    pub fn failing_release(mut self, failure: IosDeviceInputFailure) -> Self {
        self.fail_release_with = Some(failure);
        self
    }

    pub fn sent(&self) -> Vec<Vec<IosDeviceTouchContact>> {
        locked(&self.state).0.clone()
    }
}

#[async_trait]
impl IosDeviceMultiTouchSending for FakeMultiTouchSender {
    async fn send_touch_contacts(&self, contacts: &[IosDeviceTouchContact]) -> Result<(), IosDeviceScreenReaderError> {
        let mut state = locked(&self.state);
        let index = state.0.len();
        let is_release = !contacts.is_empty() && contacts.iter().all(|contact| !contact.touching);
        if state.1
            && is_release
            && let Some(failure) = &self.fail_release_with
        {
            return Err(failure.clone().into());
        }
        if !state.1 && self.fail_at_index == Some(index) {
            state.1 = true;
            return Err(self.failure.clone().into());
        }
        state.0.push(contacts.to_vec());
        Ok(())
    }
}

#[derive(Default)]
pub(super) struct FakeKeyChordSender {
    sent: Mutex<Vec<Vec<u16>>>,
}

impl FakeKeyChordSender {
    pub fn sent(&self) -> Vec<Vec<u16>> {
        locked(&self.sent).clone()
    }
}

#[async_trait]
impl IosDeviceKeyChordSending for FakeKeyChordSender {
    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceScreenReaderError> {
        locked(&self.sent).push(usages.to_vec());
        Ok(())
    }
}

#[derive(Default)]
struct ReaderState {
    phrases: Vec<VoiceOverPhrase>,
    cursor: Option<VoiceOverCursor>,
    senders: Vec<EventSender<()>>,
    last_mark: u64,
    announcements: Vec<VoiceOverAnnouncement>,
    starts: usize,
}

/// A reader of VoiceOver's log in memory: tests say phrases and move the cursor as the device would.
#[derive(Default)]
pub(super) struct FakeSpeechReader {
    state: Mutex<ReaderState>,
    start_failure: Option<IosDeviceVoiceOverSpeechFailure>,
}

impl FakeSpeechReader {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn with_cursor(cursor: VoiceOverCursor) -> Arc<Self> {
        let reader = Self::default();
        locked(&reader.state).cursor = Some(cursor);
        Arc::new(reader)
    }

    pub fn failing(failure: IosDeviceVoiceOverSpeechFailure) -> Arc<Self> {
        Arc::new(Self { start_failure: Some(failure), ..Self::default() })
    }

    pub fn starts(&self) -> usize {
        locked(&self.state).starts
    }

    pub fn announce(&self, text: &str) {
        let mut state = locked(&self.state);
        let mark = state.announcements.last().map_or(0, |last| last.mark) + 1;
        state.announcements.push(VoiceOverAnnouncement {
            text: text.to_owned(),
            time: at(200),
            mark,
            pid: Some(1621),
            process_name: Some("Sample".to_owned()),
        });
    }

    /// One utterance: its parts share `request`.
    pub fn say(&self, parts: &[&str], request: u64) {
        let mut state = locked(&self.state);
        for part in parts {
            state.last_mark += 1;
            let phrase = VoiceOverPhrase::new(*part, at(100), state.last_mark, request);
            state.phrases.push(phrase);
        }
        for sender in &state.senders {
            sender.send(());
        }
    }

    pub fn focus(&self, cursor: VoiceOverCursor) {
        let mut state = locked(&self.state);
        state.cursor = Some(cursor);
        for sender in &state.senders {
            sender.send(());
        }
    }
}

#[async_trait]
impl VoiceOverSpeechReading for FakeSpeechReader {
    async fn speech(&self, mark: Option<u64>) -> (Vec<VoiceOverPhrase>, u64) {
        let state = locked(&self.state);
        let selected =
            state.phrases.iter().filter(|phrase| mark.is_none_or(|since| phrase.mark > since)).cloned().collect();
        (selected, state.last_mark.max(mark.unwrap_or(0)))
    }
}

#[async_trait]
impl IosDeviceVoiceOverSpeechReading for FakeSpeechReader {
    async fn start(&self) -> Result<(), IosDeviceVoiceOverSpeechFailure> {
        locked(&self.state).starts += 1;
        self.start_failure.clone().map_or(Ok(()), Err)
    }

    fn announcements(&self, mark: Option<u64>) -> (Vec<VoiceOverAnnouncement>, u64) {
        let state = locked(&self.state);
        let selected =
            state.announcements.iter().filter(|item| mark.is_none_or(|since| item.mark > since)).cloned().collect();
        (selected, state.announcements.last().map_or(0, |last| last.mark).max(mark.unwrap_or(0)))
    }

    fn cursor(&self) -> Option<VoiceOverCursor> {
        locked(&self.state).cursor.clone()
    }

    fn changes(&self) -> EventStream<()> {
        let (sender, stream) = event_stream::<()>(Buffering::Newest(1));
        locked(&self.state).senders.push(sender);
        stream
    }
}

/// A key press that makes VoiceOver move to `cursor` and say `parts`, as the device does.
pub(super) struct SpeakingKeySender {
    reader: Arc<FakeSpeechReader>,
    cursor: Option<VoiceOverCursor>,
    parts: Vec<&'static str>,
    keys: FakeKeyChordSender,
}

impl SpeakingKeySender {
    pub fn new(reader: Arc<FakeSpeechReader>, cursor: Option<VoiceOverCursor>, parts: &[&'static str]) -> Self {
        Self { reader, cursor, parts: parts.to_vec(), keys: FakeKeyChordSender::default() }
    }

    pub fn sent(&self) -> Vec<Vec<u16>> {
        self.keys.sent()
    }
}

#[async_trait]
impl IosDeviceKeyChordSending for SpeakingKeySender {
    async fn send_key_chord(&self, usages: &[u16]) -> Result<(), IosDeviceScreenReaderError> {
        self.keys.send_key_chord(usages).await?;
        if let Some(cursor) = &self.cursor {
            self.reader.focus(cursor.clone());
        }
        if !self.parts.is_empty() {
            self.reader.say(&self.parts, 1);
        }
        Ok(())
    }
}
