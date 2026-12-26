//! The keyboard Trail plugs into an Emulator for TalkBack's shortcuts with the Meta key, which the
//! Emulator's own keyboard does not have. It is plugged on the first shortcut and stays: plugging
//! takes longer than most phrases, so a keyboard per shortcut would let TalkBack finish each one.

use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use futures_util::future::{BoxFuture, FutureExt, Shared};
use tokio::task::AbortHandle;
use trail_android::log::DEVICE as LOG;
use trail_android::{AndroidTalkBackShortcut, uhid_keyboard};
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::command_pipe::AndroidCommandPipe;

pub type AndroidKeyboardOpener = Arc<dyn Fn() -> Arc<dyn AndroidCommandPipe> + Send + Sync>;
/// Whether the device lists the keyboard among its input devices.
pub type AndroidKeyboardListing = Arc<dyn Fn() -> BoxFuture<'static, TrailResult<bool>> + Send + Sync>;

/// One keyboard, from the moment its command starts. Once its pipe has an ending it is never used
/// again: the next shortcut plugs another.
struct Plug {
    keyboard: Arc<dyn AndroidCommandPipe>,
    ready: Shared<BoxFuture<'static, TrailResult<()>>>,
    plugging: AbortHandle,
}

pub struct AndroidEmulatorTalkBackKeyboard {
    open: AndroidKeyboardOpener,
    is_listed: AndroidKeyboardListing,
    clock: SharedClock,
    plug: Mutex<Option<Plug>>,
}

impl AndroidEmulatorTalkBackKeyboard {
    pub const NAME: &'static str = "Trail keyboard";
    /// Time for `InputReader` to use a keyboard it already lists.
    const SETTLE: Duration = Duration::from_millis(350);
    const REPORT_GAP: Duration = Duration::from_millis(10);
    const PLUG_TIMEOUT: Duration = Duration::from_secs(5);

    pub fn new(open: AndroidKeyboardOpener, is_listed: AndroidKeyboardListing, clock: SharedClock) -> Self {
        Self { open, is_listed, clock, plug: Mutex::new(None) }
    }

    pub async fn send(&self, shortcut: &AndroidTalkBackShortcut) -> TrailResult<()> {
        let reports = uhid_keyboard::reports(shortcut)?;
        let (keyboard, ready) = self.plugged();
        ready.await?;
        // One write: a cancelled command never leaves a key held.
        keyboard.write(&Self::chord_events(&reports))?;
        self.clock.sleep_for(Self::REPORT_GAP * reports.len() as u32).await;
        // Never sent again: part of the chord may have arrived.
        match keyboard.ending() {
            Some(ending) => Err(failure(&ending)),
            None => Ok(()),
        }
    }

    /// Starts plugging the keyboard, without waiting for it. What fails is reported by the first
    /// shortcut, which plugs it again.
    pub fn prepare(&self) {
        // Its task already runs: nothing has to wait on it here.
        let _ = self.plugged();
    }

    /// Returns once the keyboard is gone, plugged or still being plugged.
    pub async fn unplug(&self) {
        let plug = self.plug.lock().unwrap_or_else(PoisonError::into_inner).take();
        if let Some(plug) = plug {
            plug.plugging.abort();
            plug.keyboard.close().await;
        }
    }

    /// The keyboard in use, or a new one, with what tells when it takes keys.
    fn plugged(&self) -> (Arc<dyn AndroidCommandPipe>, Shared<BoxFuture<'static, TrailResult<()>>>) {
        let mut current = self.plug.lock().unwrap_or_else(PoisonError::into_inner);
        let plug = match current.take() {
            Some(plug) if plug.keyboard.ending().is_none() => plug,
            _ => self.start_plugging(),
        };
        let plug = current.insert(plug);
        (plug.keyboard.clone(), plug.ready.clone())
    }

    fn start_plugging(&self) -> Plug {
        let keyboard = (self.open)();
        let (plugged, is_listed, clock) = (keyboard.clone(), self.is_listed.clone(), self.clock.clone());
        let task = tokio::spawn(async move {
            let outcome = wait_until_listed(&*plugged, &is_listed, &clock).await;
            if let Err(error) = &outcome {
                LOG.debug("TalkBack keyboard not plugged", &[("error", LogValue::error(error))]);
                plugged.close().await;
            }
            outcome
        });
        let plugging = task.abort_handle();
        // Aborted by an unplug.
        let ready = task.map(|joined| joined.unwrap_or_else(|_| Err(failure("closed")))).boxed().shared();
        Plug { keyboard, ready, plugging }
    }

    /// Android's hid tool reads a sequence of events and removes the keyboard at the end of its
    /// input, including when the Session goes away.
    fn register_event() -> String {
        let descriptor = numbers(&uhid_keyboard::REPORT_DESCRIPTOR);
        let name = Self::NAME;
        format!(
            r#"{{"id":1,"command":"register","name":"{name}","vid":0,"pid":0,"bus":"USB","descriptor":[{descriptor}]}}"#
        ) + "\n"
    }

    fn chord_events(reports: &[[u8; 8]]) -> String {
        let gap = Self::REPORT_GAP.as_millis();
        reports
            .iter()
            .map(|report| {
                let bytes = numbers(report);
                format!(r#"{{"id":1,"command":"report","report":[{bytes}]}}"#)
                    + "\n"
                    + &format!(r#"{{"id":1,"command":"delay","duration":{gap}}}"#)
                    + "\n"
            })
            .collect()
    }
}

async fn wait_until_listed(
    keyboard: &dyn AndroidCommandPipe,
    is_listed: &AndroidKeyboardListing,
    clock: &SharedClock,
) -> TrailResult<()> {
    keyboard.write(&AndroidEmulatorTalkBackKeyboard::register_event())?;
    let started = clock.now();
    while !is_listed().await? {
        if let Some(ending) = keyboard.ending() {
            return Err(failure(&ending));
        }
        let waited = Duration::from_nanos(clock.now().saturating_sub(started));
        if waited >= AndroidEmulatorTalkBackKeyboard::PLUG_TIMEOUT {
            return Err(failure("not listed"));
        }
        clock.sleep_for(Duration::from_millis(50)).await;
    }
    clock.sleep_for(AndroidEmulatorTalkBackKeyboard::SETTLE).await;
    Ok(())
}

fn numbers(bytes: &[u8]) -> String {
    bytes.iter().map(u8::to_string).collect::<Vec<_>>().join(",")
}

fn failure(ending: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InputUnsupported, "The emulator could not send the TalkBack shortcut.")
        .detail("keyboard", ending)
}

#[cfg(test)]
mod tests {
    use async_trait::async_trait;

    use super::*;

    #[derive(Default)]
    struct FakePipe {
        text: Mutex<String>,
        ending: Mutex<Option<String>>,
    }

    impl FakePipe {
        fn events(&self) -> Vec<serde_json::Value> {
            self.text.lock().unwrap().lines().map(|line| serde_json::from_str(line).unwrap()).collect()
        }
    }

    #[async_trait]
    impl AndroidCommandPipe for FakePipe {
        fn ending(&self) -> Option<String> {
            self.ending.lock().unwrap().clone()
        }

        fn write(&self, text: &str) -> TrailResult<()> {
            self.text.lock().unwrap().push_str(text);
            Ok(())
        }

        async fn close(&self) {
            *self.ending.lock().unwrap() = Some("closed".to_owned());
        }
    }

    type Pipes = Arc<Mutex<Vec<Arc<FakePipe>>>>;

    fn keyboard() -> (AndroidEmulatorTalkBackKeyboard, Pipes) {
        let pipes = Pipes::default();
        let opened = pipes.clone();
        let open: AndroidKeyboardOpener = Arc::new(move || {
            let pipe = Arc::new(FakePipe::default());
            opened.lock().unwrap().push(pipe.clone());
            pipe
        });
        let listed: AndroidKeyboardListing = Arc::new(|| async { Ok(true) }.boxed());
        (AndroidEmulatorTalkBackKeyboard::new(open, listed, trail_base::ContinuousRuntimeClock::shared()), pipes)
    }

    fn endings(pipes: &Pipes) -> Vec<Option<String>> {
        pipes.lock().unwrap().iter().map(|pipe| pipe.ending()).collect()
    }

    #[tokio::test]
    async fn shortcuts_share_one_keyboard_and_each_releases_all_its_keys() {
        let (keyboard, pipes) = keyboard();
        keyboard.send(&AndroidTalkBackShortcut::ENHANCED_FIRST).await.unwrap();
        keyboard.send(&AndroidTalkBackShortcut::ENHANCED_FIRST).await.unwrap();

        assert_eq!(endings(&pipes), [None]);
        let events = pipes.lock().unwrap()[0].events();
        assert_eq!(events[0]["command"], "register");
        assert_eq!(events[0]["descriptor"], serde_json::json!(uhid_keyboard::REPORT_DESCRIPTOR.to_vec()));
        let reports: Vec<_> = events.iter().filter_map(|event| event.get("report").cloned()).collect();
        let chord = [
            serde_json::json!([9, 0, 0, 0, 0, 0, 0, 0]),
            serde_json::json!([9, 0, 80, 0, 0, 0, 0, 0]),
            serde_json::json!([9, 0, 0, 0, 0, 0, 0, 0]),
            serde_json::json!([0, 0, 0, 0, 0, 0, 0, 0]),
        ];
        assert_eq!(reports, [chord.clone(), chord].concat());
    }

    #[tokio::test]
    async fn a_keyboard_that_went_away_is_plugged_again_on_the_next_shortcut() {
        let (keyboard, pipes) = keyboard();
        keyboard.send(&AndroidTalkBackShortcut::ENHANCED_NEXT).await.unwrap();
        keyboard.unplug().await;
        keyboard.send(&AndroidTalkBackShortcut::ENHANCED_NEXT).await.unwrap();
        assert_eq!(endings(&pipes), [Some("closed".to_owned()), None]);
    }

    #[tokio::test]
    async fn a_keyboard_still_being_plugged_is_closed_when_the_session_ends() {
        let (keyboard, pipes) = keyboard();
        keyboard.prepare();
        keyboard.unplug().await;
        assert_eq!(endings(&pipes), [Some("closed".to_owned())]);
    }
}
