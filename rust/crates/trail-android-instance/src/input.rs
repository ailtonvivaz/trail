use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::unavailable;
use trail_logging::LogValue;
use trail_runtime::{InteractivePointerEvent, InteractivePointerPhase as Phase};

use super::{Control, LOG, surface};

pub(super) fn type_command(text: &str) -> TrailResult<String> {
    if text.is_empty() || text.len() > 2048 || text.contains('\0') {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Enter 1 to 2048 bytes of UTF-8 text without null characters.",
        ));
    }
    // The line grammar splits whitespace. Submit the exact UTF-8 bytes in a single command.
    Ok(format!("type64 {}", STANDARD.encode(text.as_bytes())))
}

impl super::Channel {
    pub(super) async fn replace_focused(&mut self, editor: surface::Editor, text: &str) -> TrailResult<()> {
        let change = if text.is_empty() { "key DEL".to_owned() } else { type_command(text)? };
        match editor {
            // A View can receive raw keys without the window's shortcut dispatch.
            surface::Editor::View => {
                self.input("key MOVE_END 1 ctrl").await?;
                self.input("key MOVE_HOME 1 ctrl shift").await?;
            }
            surface::Editor::Virtual => self.input("key A 1 ctrl").await?,
        }
        self.input(&change).await
    }
}

pub(super) struct Contact {
    gesture: String,
    display: surface::Display,
}

impl Control {
    pub(super) async fn touch(&self, event: InteractivePointerEvent) -> TrailResult<()> {
        let mut slot = self.contact.lock().await;
        let phase = event.phase();
        if phase == Phase::Began {
            if slot.take().is_some() {
                self.exchange(async |channel| channel.input("touch cancel 0 0").await).await?;
            }
            let display = self.exchange(async |channel| self.display(channel).await).await?;
            *slot = Some(Contact { gesture: event.gesture_id.clone(), display });
        }
        let Some(active) = slot.as_ref().filter(|c| c.gesture == event.gesture_id) else {
            return if phase == Phase::Cancelled { Ok(()) } else { Err(unavailable("instance_contact_ended")) };
        };
        let verb = match phase {
            Phase::Began => "down",
            Phase::Moved => "move",
            Phase::Ended => "up",
            Phase::Cancelled => "cancel",
        };
        let (x, y) = active.display.pixels(event.contacts[0].point);
        let outcome = self
            .exchange(async |channel| {
                if phase != Phase::Cancelled && self.display(channel).await? != active.display {
                    return Err(surface::stale_input());
                }
                channel.input(&format!("touch {verb} {x} {y}")).await
            })
            .await;
        if outcome.is_err()
            && phase != Phase::Cancelled
            && let Err(error) = self.exchange(async |channel| channel.input("touch cancel 0 0").await).await
        {
            LOG.debug("Android contact cancellation failed", &[("error.code", LogValue::public(error.code))]);
        }
        if event.is_final() || outcome.is_err() {
            *slot = None;
        }
        outcome
    }
}
