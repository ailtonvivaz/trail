//! Host connection to the guest `dtuhidd` digitizer service, held for the life of a Session.
//!
//! `dtuhidd` creates its virtual HID services per peer (~0.4 s) and resets them the instant the
//! host peer disconnects, so a short-lived client loses its events (sim-use
//! `001-dtuhidd-short-lived-clients`). A persistent connection pays that once, in `prepare`, and
//! sends later events one way, with a guest barrier between key chords. The reply is the only
//! proof a daemon is behind the port: launchd vends a port for a demand-launched job that cannot
//! run, and sends to it report no error.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::dtuhid_channel::IosSimulatorDtuhidChannel;
use crate::dtuhid_wire::liveness_probe;
use crate::input_plan::IosSimulatorInputPlan;
use crate::native::XpcObject;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosSimulatorDtuhidTiming {
    /// Covers the demand launch of `dtuhidd` on the first send.
    pub liveness_timeout: Duration,
    /// Device-open after the peer activated; paid once so later events are never dropped.
    pub activation_tail: Duration,
    /// `dtuhidd` declares a 10 s minimum runtime: launchd throttles an early-aborted respawn.
    pub retry_backoff: Duration,
    pub attempts: u32,
}

impl Default for IosSimulatorDtuhidTiming {
    fn default() -> Self {
        Self {
            liveness_timeout: Duration::from_secs(4),
            activation_tail: Duration::from_millis(200),
            retry_backoff: Duration::from_secs(4),
            attempts: 5,
        }
    }
}

pub(crate) struct IosSimulatorDtuhidConnection {
    channel: Arc<dyn IosSimulatorDtuhidChannel>,
    timing: IosSimulatorDtuhidTiming,
}

fn interrupted_peer() -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID connection was interrupted.")
}

impl IosSimulatorDtuhidConnection {
    pub(crate) fn new(channel: Arc<dyn IosSimulatorDtuhidChannel>, timing: IosSimulatorDtuhidTiming) -> Self {
        Self { channel, timing }
    }

    /// Proves a live, activated `dtuhidd` before the first event, and again after the peer went
    /// away (its services were reset). Retried because `dtuhidd` aborts when it starts before the
    /// guest has a display, leaving a throttled job whose port swallows every send.
    pub(crate) async fn activate_if_needed(&self) -> TrailResult<()> {
        if !self.channel.needs_reactivation() {
            return Ok(());
        }
        let mut last_error = None;
        for attempt in 1..=self.timing.attempts.max(1) {
            match self.channel.request(liveness_probe(), self.timing.liveness_timeout).await {
                Ok(_) => {
                    tokio::time::sleep(self.timing.activation_tail).await;
                    self.channel.mark_activated();
                    return Ok(());
                }
                Err(error) => {
                    LOG.debug(
                        "dtuhidd liveness attempt failed",
                        &[("attempt", LogValue::public(attempt)), ("cause", LogValue::error(&error))],
                    );
                    last_error = Some(error);
                    if attempt >= self.timing.attempts {
                        break;
                    }
                    tokio::time::sleep(self.timing.retry_backoff).await;
                }
            }
        }
        Err(TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator HID service did not answer.")
            .retryable(true)
            .detail("cause", "dtuhidd_unresponsive")
            .detail("underlying", last_error.map_or("none", |_| "TrailError")))
    }

    pub(crate) fn send(&self, message: &XpcObject) -> TrailResult<()> {
        self.channel.send(message)
    }

    pub(crate) async fn send_barrier(&self) {
        self.channel.send_barrier().await;
    }

    /// The host's send barrier can complete while the guest is still draining earlier key events.
    /// Start the inter-key delay only after the same guest has answered. The key is already up, so a
    /// slow reply cannot extend the press or trigger auto-repeat.
    pub(crate) async fn confirm_key_release(&self) -> TrailResult<()> {
        let confirmed = async {
            if self.channel.needs_reactivation() {
                return Err(interrupted_peer());
            }
            self.channel.request(liveness_probe(), self.timing.liveness_timeout).await?;
            if self.channel.needs_reactivation() {
                return Err(interrupted_peer());
            }
            Ok(())
        };
        // The chord has already gone out. Do not retry on a new peer.
        confirmed.await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    pub(crate) fn close(&self) {
        self.channel.cancel();
    }
}
