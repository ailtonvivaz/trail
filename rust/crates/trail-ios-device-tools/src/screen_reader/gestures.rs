//! The one VoiceOver touch gesture left on a physical iPhone: exploring a point with a finger tap
//! (iOS 27 and later; on iOS 26 host touches do not reach VoiceOver). The 16 commands go through the
//! keyboard.

use std::sync::Arc;
use std::time::Duration;

use futures_core::future::BoxFuture;
use trail_ios_device_contracts::{IosDevicePanelPoint, IosDeviceTouchContact};
use trail_logging::LogValue;
use trail_runtime::NormalizedPoint;

use super::{IosDeviceMultiTouchSending, IosDeviceScreenReaderError};

/// One multi-touch HID frame of a VoiceOver gesture and how long to hold before the next frame.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct IosDeviceTouchFrame {
    pub contacts: Vec<IosDeviceTouchContact>,
    pub hold: Duration,
}

/// The wait between two frames.
pub(crate) type IosDeviceTouchPause = Arc<dyn Fn(Duration) -> BoxFuture<'static, ()> + Send + Sync>;

pub(crate) struct IosDeviceVoiceOverGestures;

impl IosDeviceVoiceOverGestures {
    const FIRST_CONTACT_ID: u8 = 2;
    const RELEASE_HOLD: Duration = Duration::from_millis(30);
    const SINGLE_TAP_DOWN_HOLD: Duration = Duration::from_millis(30);

    pub fn pause() -> IosDeviceTouchPause {
        Arc::new(|duration| Box::pin(tokio::time::sleep(duration)))
    }

    /// HID frames for exploring a normalized point with a single finger tap.
    pub fn frames_for_explore_point(point: NormalizedPoint) -> Vec<IosDeviceTouchFrame> {
        let panel = IosDevicePanelPoint::normalized(point);
        let frame = |touching, hold| IosDeviceTouchFrame {
            contacts: vec![IosDeviceTouchContact { id: Self::FIRST_CONTACT_ID, touching, point: panel }],
            hold,
        };
        vec![frame(true, Self::SINGLE_TAP_DOWN_HOLD), frame(false, Self::RELEASE_HOLD)]
    }

    /// Sends `frames` in order; if a send fails, or the call is dropped, while contacts are down, a
    /// best-effort release frame for the active contacts is sent.
    pub async fn perform(
        frames: &[IosDeviceTouchFrame],
        sender: Arc<dyn IosDeviceMultiTouchSending>,
        pause: &IosDeviceTouchPause,
    ) -> Result<(), IosDeviceScreenReaderError> {
        let mut contacts = ActiveContacts { sender, active: Vec::new() };
        for frame in frames {
            // Down before the send: dropped during it, the frame may still reach the device.
            let before = contacts.active.clone();
            contacts.touch(&frame.contacts);
            if let Err(error) = contacts.sender.send_touch_contacts(&frame.contacts).await {
                // A refused frame put nothing down.
                contacts.active = before;
                if let Some((sender, release)) = contacts.take_release() {
                    send_release(sender, release).await;
                }
                return Err(error);
            }
            contacts.lift(&frame.contacts);
            if !frame.hold.is_zero() {
                pause(frame.hold).await;
            }
        }
        Ok(())
    }
}

/// The contacts that are down. Dropped with any still down (the caller went away mid-gesture), it
/// releases them on a task of its own.
struct ActiveContacts {
    sender: Arc<dyn IosDeviceMultiTouchSending>,
    active: Vec<IosDeviceTouchContact>,
}

impl ActiveContacts {
    fn touch(&mut self, contacts: &[IosDeviceTouchContact]) {
        for contact in contacts.iter().filter(|contact| contact.touching) {
            match self.active.iter_mut().find(|active| active.id == contact.id) {
                Some(active) => *active = *contact,
                None => self.active.push(*contact),
            }
        }
    }

    fn lift(&mut self, contacts: &[IosDeviceTouchContact]) {
        self.active.retain(|active| !contacts.iter().any(|contact| !contact.touching && contact.id == active.id));
    }

    fn take_release(&mut self) -> Option<(Arc<dyn IosDeviceMultiTouchSending>, Vec<IosDeviceTouchContact>)> {
        if self.active.is_empty() {
            return None;
        }
        let release = std::mem::take(&mut self.active)
            .into_iter()
            .map(|contact| IosDeviceTouchContact { touching: false, ..contact })
            .collect();
        Some((self.sender.clone(), release))
    }
}

impl Drop for ActiveContacts {
    fn drop(&mut self) {
        let Some((sender, release)) = self.take_release() else { return };
        match tokio::runtime::Handle::try_current() {
            Ok(runtime) => {
                runtime.spawn(send_release(sender, release));
            }
            Err(error) => crate::tool_provider::SCREEN_READER_LOG.debug(
                "physical device voiceover gesture left contacts down: no runtime to release them",
                &[("error", LogValue::error(&error))],
            ),
        }
    }
}

async fn send_release(sender: Arc<dyn IosDeviceMultiTouchSending>, release: Vec<IosDeviceTouchContact>) {
    if let Err(error) = sender.send_touch_contacts(&release).await {
        crate::tool_provider::SCREEN_READER_LOG.debug(
            "physical device voiceover gesture release after cut gesture failed",
            &[("error", LogValue::error(&error))],
        );
    }
}
