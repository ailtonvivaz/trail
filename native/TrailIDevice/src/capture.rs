//! Screenshots through `com.apple.coredevice.screencaptureservice`, as their own actor on the generation thread.
//!
//! Why an actor of its own (measured on iPhone 17 Pro, iOS 27):
//! - The service client is kept open between captures. Connecting costs 2-9 ms, but the first capture on a new
//!   client costs +110 ms (8-bit screen) to +390-425 ms (16-bit P3 screen) over a warm one, on USB and Wi-Fi
//!   alike: that cost is the service's, per client.
//! - A capture (0.1-1 s) no longer waits behind, or holds, the media actor (stream open/close/status) nor the
//!   touch actor.
//! - The device takes one capture at a time (a second concurrent request is refused with "A screenshot capture
//!   is already in progress", F6), so this actor serves them one by one.
//!
//! A capture that fails on the kept client may have hit a link the device closed while idle: the client is
//! dropped and the capture is tried once more on a fresh one. Any failure drops the client.

use std::time::Duration;

use idevice::core_device::{ImageFormat, ScreenCaptureServiceClient};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use idevice::{ReadWrite, RsdService};
use tokio::sync::{mpsc, oneshot};

use crate::generation::{EventSink, Failure, TunnelProbe};
use crate::tools::{Probed, drops_link};

/// Budget of one capture, connect included (the device took 1-5 s over Wi-Fi with large PNGs).
const SCREENSHOT_WITHIN: Duration = Duration::from_secs(15);

type Screens = ScreenCaptureServiceClient<Box<dyn ReadWrite>>;

/// A PNG of the primary display.
pub(crate) struct CaptureCommand {
    pub(crate) reply: oneshot::Sender<Result<Vec<u8>, Probed>>,
}

/// What the generation's serve loop sends the capture actor.
pub(crate) enum CaptureMsg {
    Command(CaptureCommand),
    /// The tunnel is gone: answer every capture `unavailable` from now on.
    TunnelLost,
}

struct CaptureHost {
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    probe: TunnelProbe,
    /// The service client kept open between captures; `None` until the first one and after a failure.
    client: Option<Screens>,
}

impl CaptureHost {
    async fn connect(&mut self) -> Result<Screens, Failure> {
        Screens::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(|error| ("unavailable", format!("screen capture service: {error:?}")))
    }

    async fn shoot(client: &mut Screens) -> Result<Vec<u8>, Failure> {
        client
            .take_screenshot(None, ImageFormat::Png)
            .await
            .map_err(|error| ("other", format!("screenshot: {error:?}")))
    }

    /// One capture on the kept client, or on a new one. A failure on a kept client is retried once on a fresh
    /// client (the device may have closed the idle link); the client is kept only after a success.
    async fn capture(&mut self, events: &EventSink) -> Result<Vec<u8>, Failure> {
        if let Some(mut client) = self.client.take() {
            match Self::shoot(&mut client).await {
                Ok(png) => {
                    self.client = Some(client);
                    return Ok(png);
                }
                Err(failure) => events.issue(format!("kept screen capture client failed, reconnecting: {}", failure.1)),
            }
        }
        let mut client = self.connect().await?;
        let png = Self::shoot(&mut client).await?;
        self.client = Some(client);
        Ok(png)
    }

    async fn handle(&mut self, command: CaptureCommand, events: &EventSink) {
        let result = match tokio::time::timeout(SCREENSHOT_WITHIN, self.capture(events)).await {
            Ok(result) => result,
            Err(_) => {
                // A timed-out client may still deliver a late answer: never reuse it.
                self.client = None;
                Err(("timeout", "no screenshot within 15 s".to_string()))
            }
        };
        let result = match result {
            Ok(png) => Ok(png),
            Err(failure) if drops_link(&failure) => {
                let tunnel = self.probe.check().await;
                events.issue(format!("{} ({}): tunnel {}", failure.1, failure.0, tunnel.as_str()));
                Err(Probed { failure, tunnel: Some(tunnel) })
            }
            Err(failure) => Err(failure.into()),
        };
        let _ = command.reply.send(result);
    }
}

/// The capture actor: one capture at a time, as its own future polled beside the serve loop's other actors. Ends
/// when its channel closes (the generation is closing); the kept client goes with it.
pub(crate) async fn run_capture(
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    mut messages: mpsc::UnboundedReceiver<CaptureMsg>,
    events: EventSink,
    probe: TunnelProbe,
) {
    let mut host = CaptureHost { adapter, rsd, probe, client: None };
    let mut lost = false;
    while let Some(message) = messages.recv().await {
        match message {
            CaptureMsg::TunnelLost => {
                lost = true;
                host.client = None;
            }
            CaptureMsg::Command(command) if lost => {
                let _ = command.reply.send(Err(Probed::gone(("unavailable", "the tunnel to the device is closed".to_string()))));
            }
            CaptureMsg::Command(command) => host.handle(command, &events).await,
        }
    }
}
