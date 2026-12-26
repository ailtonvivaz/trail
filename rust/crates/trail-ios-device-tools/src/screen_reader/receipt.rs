//! An input VoiceOver has been sent, and the wait for what it says after it.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{ContinuousRuntimeClock, EventStream};
use trail_ios_device_contracts::IosDeviceStateToolsConnection;
use trail_ios_shared::{VoiceOverCursor, VoiceOverPhrase, VoiceOverReceiptWait};
use trail_runtime::ScreenRect;
use trail_tools::{ScreenReaderCommandPath, ScreenReaderUtterance};

use super::IosDeviceVoiceOverSpeechReading;

/// How long a command's receipt waits for VoiceOver: it speaks ~100-250 ms after the cursor moves,
/// and an activation that navigates leaves the cursor empty for up to ~1.5 s before the new screen
/// speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct IosDeviceScreenReaderTiming {
    pub quiet: Duration,
    pub wait: Duration,
    pub navigating_wait: Duration,
}

impl IosDeviceScreenReaderTiming {
    pub const STANDARD: Self = Self {
        quiet: Duration::from_millis(300),
        wait: Duration::from_millis(1_500),
        navigating_wait: Duration::from_millis(3_000),
    };
}

pub(crate) struct IosDeviceScreenReaderWatch {
    pub reader: Arc<dyn IosDeviceVoiceOverSpeechReading>,
    pub since: u64,
    pub cursor_before: Option<VoiceOverCursor>,
    pub signals: EventStream<()>,
}

/// The wait runs after the device's order is released, so the next input can interrupt the speech as
/// a person's would.
pub(crate) struct IosDeviceScreenReaderSent {
    pub path: ScreenReaderCommandPath,
    pub wait: Duration,
    pub quiet: Duration,
    /// `None` when the speech reader could not open: the input went without a receipt.
    pub reader: Option<IosDeviceScreenReaderWatch>,
}

impl IosDeviceScreenReaderSent {
    pub async fn observe(self) -> IosDeviceScreenReaderReading {
        let Some(watch) = self.reader else {
            return IosDeviceScreenReaderReading {
                path: self.path,
                utterances: Vec::new(),
                cursor_before: None,
                cursor_after: None,
                viewport: None,
            };
        };
        let phrases = VoiceOverReceiptWait::await_speech(
            watch.since,
            self.wait,
            self.quiet,
            watch.reader.as_ref(),
            watch.signals,
            &ContinuousRuntimeClock,
        )
        .await;
        IosDeviceScreenReaderReading {
            path: self.path,
            utterances: utterances(&phrases),
            cursor_before: watch.cursor_before,
            cursor_after: watch.reader.cursor(),
            viewport: None,
        }
    }
}

/// What a command or point move saw of VoiceOver, plus the screen viewport (points, as the interface
/// is turned) the cursor's frame is normalized by. No accessibility tree is read for it.
#[derive(Debug, Clone)]
pub(crate) struct IosDeviceScreenReaderReading {
    pub path: ScreenReaderCommandPath,
    pub utterances: Vec<ScreenReaderUtterance>,
    pub cursor_before: Option<VoiceOverCursor>,
    pub cursor_after: Option<VoiceOverCursor>,
    /// `None` when the connection does not know it: the receipt's cursor then has no frame.
    pub viewport: Option<ScreenRect>,
}

impl IosDeviceScreenReaderReading {
    /// The same reading with the connection's current screen viewport; read only when there is a
    /// cursor to place.
    pub async fn with_viewport(mut self, connection: &dyn IosDeviceStateToolsConnection) -> Self {
        if self.cursor_after.is_some() {
            self.viewport = connection.screen_viewport_in_points().await;
        }
        self
    }
}

pub(crate) fn utterances(phrases: &[VoiceOverPhrase]) -> Vec<ScreenReaderUtterance> {
    phrases.iter().map(VoiceOverPhrase::screen_reader_utterance).collect()
}
