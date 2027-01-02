//! How often the app itself draws. The engines let it draw as often as the screen allows, and every drawn screen
//! costs processor time, even with nobody watching. Input and commands do not follow this rate, and animations keep
//! their duration.
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};

use futures_util::future::BoxFuture;
use tokio::sync::Mutex;
use trail_base::TrailResult;
use trail_logging::LogValue;

use super::registry::LOG;

type Apply = Box<dyn Fn(u8) -> BoxFuture<'static, TrailResult<()>> + Send + Sync>;

pub struct Drawing {
    /// Sends one rate to the engine and returns once it confirmed.
    apply: Apply,
    wanted: AtomicU8,
    /// What the engine last confirmed; `None` while that is not known.
    confirmed: Mutex<Option<u8>>,
}

impl Drawing {
    /// Enough for a Scenario to see every screen as soon as it would at the full rate.
    pub const UNWATCHED: u8 = 30;
    /// While someone uses the app, or a recording needs every picture.
    pub const WATCHED: u8 = 60;

    pub fn new(
        started_at: Option<u8>,
        apply: impl Fn(u8) -> BoxFuture<'static, TrailResult<()>> + Send + Sync + 'static,
    ) -> Arc<Self> {
        let wanted = AtomicU8::new(started_at.unwrap_or(Self::UNWATCHED));
        Arc::new(Self { apply: Box::new(apply), wanted, confirmed: Mutex::new(started_at) })
    }

    /// The app draws at least as often as its video needs.
    pub fn for_video(maximum_per_second: Option<u8>) -> u8 {
        if maximum_per_second.is_some_and(|rate| rate <= Self::UNWATCHED) { Self::UNWATCHED } else { Self::WATCHED }
    }

    pub async fn set(&self, per_second: u8) -> TrailResult<()> {
        self.wanted.store(per_second, Ordering::Release);
        self.settle().await
    }

    /// Changes go one at a time and each sends the latest request, so a late one cannot undo a newer.
    async fn settle(&self) -> TrailResult<()> {
        let mut confirmed = self.confirmed.lock().await;
        let wanted = self.wanted.load(Ordering::Acquire);
        if *confirmed == Some(wanted) {
            return Ok(());
        }
        *confirmed = None;
        (self.apply)(wanted).await?;
        *confirmed = Some(wanted);
        Ok(())
    }

    /// The same without waiting for the engine. Whoever comes next asks again.
    pub fn request(self: &Arc<Self>, per_second: u8) {
        self.wanted.store(per_second, Ordering::Release);
        let Ok(runtime) = tokio::runtime::Handle::try_current() else { return };
        let drawing = self.clone();
        runtime.spawn(async move {
            if let Err(error) = drawing.settle().await {
                LOG.debug("The app keeps its drawing rate", &[("error.code", LogValue::public(error.code))]);
            }
        });
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn only_a_video_faster_than_the_unwatched_rate_makes_the_app_draw_more() {
        let rates = [Some(1), Some(30), Some(31), None].map(Drawing::for_video);
        assert_eq!(rates, [Drawing::UNWATCHED, Drawing::UNWATCHED, Drawing::WATCHED, Drawing::WATCHED]);
    }

    /// An engine that does not say its rate at launch must hear it once, and a refused change is sent again.
    #[tokio::test]
    async fn a_rate_is_sent_until_the_engine_confirms_it_and_never_twice() {
        let sent = Arc::new(std::sync::Mutex::new(Vec::new()));
        let log = sent.clone();
        let drawing = Drawing::new(None, move |rate| {
            let mut sent = log.lock().unwrap();
            sent.push(rate);
            let refused = sent.len() == 2;
            Box::pin(async move { if refused { Err(crate::disconnected()) } else { Ok(()) } })
        });
        drawing.set(Drawing::UNWATCHED).await.unwrap();
        drawing.set(Drawing::UNWATCHED).await.unwrap();
        assert!(drawing.set(Drawing::WATCHED).await.is_err());
        drawing.set(Drawing::WATCHED).await.unwrap();
        assert_eq!(*sent.lock().unwrap(), [30, 60, 60]);
    }
}
