//! A keyboard Trail plugs into a physical device through scrcpy's UHID messages, for the screen
//! reader's shortcuts.
//!
//! TalkBack only hears keys that pass through the accessibility input filter. Keys injected with
//! `InputManager.injectInputEvent` (scrcpy's INJECT_KEYCODE, `adb shell input`) skip it; a UHID
//! device is a kernel input device, read by `InputReader` like a USB keyboard, so its keys reach
//! TalkBack (measured on a moto g54, TalkBack 17.1). The device lives as long as the scrcpy control
//! socket that created it.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use bytes::Bytes;
use futures_util::FutureExt as _;
use futures_util::future::{BoxFuture, Shared};
use trail_android::uhid_keyboard;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::android_scrcpy_protocol::AndroidScrcpyControlMessage;

pub struct AndroidScrcpyUhidKeyboard;

impl AndroidScrcpyUhidKeyboard {
    pub const ID: u16 = 1;
    pub const NAME: &'static str = "Trail keyboard";

    /// Time for `InputReader` to add a new keyboard before its first key counts.
    pub const SETTLE_NANOSECONDS: u64 = 1_000_000_000;
    /// Gap between reports: each is one kernel event batch, read in order.
    pub const REPORT_GAP_NANOSECONDS: u64 = 30_000_000;

    pub fn create() -> AndroidScrcpyControlMessage {
        AndroidScrcpyControlMessage::UhidCreate {
            id: Self::ID,
            vendor_id: 0,
            product_id: 0,
            name: Self::NAME.to_owned(),
            report_descriptor: Bytes::from_static(&uhid_keyboard::REPORT_DESCRIPTOR),
        }
    }
}

type Creation = Shared<BoxFuture<'static, TrailResult<()>>>;

#[derive(Default)]
struct Channels {
    with_device: Option<u64>,
    creating: Option<(u64, Creation)>,
}

/// Which scrcpy control connection already has one of Trail's UHID devices (the keyboard or the
/// touch screen). A new connection (the mirror restarted) has none, so the device is created again
/// on first use.
#[derive(Clone, Default)]
pub struct AndroidScrcpyUhidChannels {
    state: Arc<Mutex<Channels>>,
}

impl AndroidScrcpyUhidChannels {
    pub fn new() -> Self {
        Self::default()
    }

    fn lock(&self) -> MutexGuard<'_, Channels> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs `create` once per channel; concurrent uses of a new channel wait for the same creation
    /// instead of plugging two devices. A failed creation is tried again next time. The creation
    /// runs to its end even when the caller stops waiting.
    pub async fn ensure_device<F>(&self, channel: u64, create: F) -> TrailResult<()>
    where
        F: Future<Output = TrailResult<()>> + Send + 'static,
    {
        let creation = {
            let mut state = self.lock();
            if state.with_device == Some(channel) {
                return Ok(());
            }
            match &state.creating {
                Some((current, creation)) if *current == channel => creation.clone(),
                _ => {
                    let channels = self.clone();
                    let task = tokio::spawn(async move {
                        let result = create.await;
                        let mut state = channels.lock();
                        if state.creating.as_ref().is_some_and(|(current, _)| *current == channel) {
                            state.creating = None;
                        }
                        if result.is_ok() {
                            state.with_device = Some(channel);
                        }
                        result
                    });
                    let creation = task
                        .map(|result| {
                            result.unwrap_or_else(|error| {
                                Err(TrailError::new(TrailErrorCode::Internal, error.to_string()))
                            })
                        })
                        .boxed()
                        .shared();
                    state.creating = Some((channel, creation.clone()));
                    creation
                }
            }
        };
        creation.await
    }
}
