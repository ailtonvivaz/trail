//! The engine can send many frames ahead (a static AudioTrack), or several late
//! packets at once (the app's audio callback). Play each window on the host clock.
use std::sync::{Mutex, PoisonError};
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;
use trail_base::{RuntimeClock, TrailResult};
use trail_screen_recording::ScreenVideoSoundFiles;

use super::{Mixer, Output, Packet, Source};

// Leave enough time for a page of packets from a second stream to join the mix.
const LOOKBACK: u64 = 60_000_000;

struct Monitor<'a> {
    host: &'a dyn ScreenVideoSoundFiles,
    clock: &'a dyn RuntimeClock,
    zero: u64,
    mixer: Mutex<Mixer>,
    queued: Notify,
}

impl Output for &Monitor<'_> {
    fn host_nanoseconds(&self) -> u64 {
        self.host.host_nanoseconds()
    }

    fn submit(&mut self, packet: Packet) -> TrailResult<()> {
        let host = self.host_nanoseconds();
        let elapsed = self.clock.now().saturating_sub(self.zero);
        let offset = i128::from(elapsed) + i128::from(packet.host_nanoseconds) - i128::from(host);
        self.mixer.lock().unwrap_or_else(PoisonError::into_inner).add(packet, offset, elapsed)?;
        self.queued.notify_one();
        Ok(())
    }
}

impl Monitor<'_> {
    async fn listen(&self, hear: &(dyn Fn(&[u8]) + Send + Sync)) {
        let start = self.zero.saturating_add(LOOKBACK);
        loop {
            let until = self.clock.now().saturating_sub(start);
            let next = self.mixer.lock().unwrap_or_else(PoisonError::into_inner).play(until, hear);
            if let Some(deadline) = next {
                tokio::select! {
                    _ = self.clock.sleep_until(start.saturating_add(deadline)) => {}
                    _ = self.queued.notified() => {}
                }
            } else {
                self.queued.notified().await;
            }
        }
    }
}

pub(crate) async fn play(
    source: Box<dyn Source>,
    host: &dyn ScreenVideoSoundFiles,
    clock: &dyn RuntimeClock,
    hear: &(dyn Fn(&[u8]) + Send + Sync),
) -> TrailResult<()> {
    let monitor = Monitor { host, clock, zero: clock.now(), mixer: Mutex::default(), queued: Notify::new() };
    let mut sink = &monitor;
    tokio::select! {
        result = source.record(&mut sink, CancellationToken::new()) => result,
        () = monitor.listen(hear) => Ok(()),
    }
}
