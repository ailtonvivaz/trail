//! How often the app itself draws. The engine lets it draw 120 times a second, and every drawn
//! screen costs processor time, even with nobody watching. Input and commands do not follow this rate,
//! and animations keep their duration.
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};

use tokio::sync::Mutex;
use trail_base::TrailResult;
use trail_instance::invalid_reply;
use trail_logging::LogValue;

use crate::{LOG, channel::Channel};

/// Enough for a Scenario to see every screen as soon as it would at the full rate.
pub(crate) const UNWATCHED: u8 = 30;
/// While someone uses the app, or a recording needs every picture.
pub(crate) const WATCHED: u8 = 60;

pub(crate) struct Drawing {
    port: u16,
    token: String,
    wanted: AtomicU8,
    /// What the engine last confirmed; `None` while a change is not known to have arrived.
    confirmed: Mutex<Option<u8>>,
}

impl Drawing {
    /// The engine starts at `UNWATCHED`.
    pub fn new(port: u16, token: String) -> Self {
        Self { port, token, wanted: AtomicU8::new(UNWATCHED), confirmed: Mutex::new(Some(UNWATCHED)) }
    }

    pub async fn set(&self, per_second: u8) -> TrailResult<()> {
        self.wanted.store(per_second, Ordering::Release);
        self.apply().await
    }

    /// Changes go one at a time and each sends the latest request, so a late one cannot undo a newer.
    async fn apply(&self) -> TrailResult<()> {
        let mut confirmed = self.confirmed.lock().await;
        let wanted = self.wanted.load(Ordering::Acquire);
        if *confirmed == Some(wanted) {
            return Ok(());
        }
        *confirmed = None;
        let command = format!("maxfps {wanted}");
        if Channel::authenticate(self.port, &self.token).await?.command(&command).await? != command {
            return Err(invalid_reply("android_drawing_rate"));
        }
        *confirmed = Some(wanted);
        Ok(())
    }

    /// The video closed. Whoever comes next asks again.
    pub fn release(self: &Arc<Self>) {
        self.wanted.store(UNWATCHED, Ordering::Release);
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let drawing = self.clone();
        runtime.spawn(async move {
            if let Err(error) = drawing.apply().await {
                LOG.debug("The Android app keeps its drawing rate", &[("error.code", LogValue::public(error.code))]);
            }
        });
    }
}
