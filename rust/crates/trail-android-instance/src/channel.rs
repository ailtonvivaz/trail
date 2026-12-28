//! A cancelled read drops the connection. A new exchange must authenticate again.
//! The engine has no gesture receipts that can be queried after a lost reply.
use std::net::Ipv4Addr;
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpStream;
use tokio::time::timeout;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{disconnected, invalid_reply, uncertain};
use trail_logging::LogValue;

use crate::{LOG, surface};

const TIMEOUT: Duration = Duration::from_secs(8);
const MAX_LINE: u64 = 4 * 1024 * 1024;
const REQUIRED: &str = "error: this control channel wants `auth TOKEN` first (--control-token-file)";

pub(crate) struct Channel {
    io: BufReader<TcpStream>,
    // Metrics are valid only for this connection's last observed UI revision.
    screen: Option<(u64, surface::Display)>,
    pub(super) fold: Option<std::sync::Arc<crate::fold::Profile>>,
}

impl Channel {
    async fn connect(port: u16) -> TrailResult<Self> {
        let socket = TcpStream::connect((Ipv4Addr::LOCALHOST, port)).await.map_err(|_| disconnected())?;
        socket.set_nodelay(true).map_err(|_| disconnected())?;
        Ok(Self { io: BufReader::new(socket), screen: None, fold: None })
    }

    /// A successful auth line alone is not evidence of enforcement. An unprotected engine
    /// also answers "ok" when given credentials. Require its explicit refusal first.
    pub async fn authenticate(port: u16, token: &str) -> TrailResult<Self> {
        timeout(TIMEOUT, async {
            if Self::connect(port).await?.line("ping").await? != REQUIRED {
                return Err(invalid_reply("android_auth_required"));
            }
            let mut channel = Self::connect(port).await?;
            if channel.line(&format!("auth {token}")).await? != "ok" {
                return Err(invalid_reply("android_auth_denied"));
            }
            if channel.line("checked ping").await? != "ok pong" {
                return Err(invalid_reply("android_control_version"));
            }
            Ok(channel)
        })
        .await
        .map_err(|_| disconnected())?
    }

    async fn send(&mut self, command: &str) -> TrailResult<()> {
        if command.contains(['\r', '\n']) || command.len() > 4096 {
            return Err(invalid_reply("android_request"));
        }
        let line = format!("{command}\n");
        self.io.get_mut().write_all(line.as_bytes()).await.map_err(|_| disconnected())
    }

    async fn line(&mut self, command: &str) -> TrailResult<String> {
        self.send(command).await?;
        let mut bytes = Vec::new();
        (&mut self.io).take(MAX_LINE + 1).read_until(b'\n', &mut bytes).await.map_err(|_| disconnected())?;
        if bytes.is_empty() {
            return Err(disconnected());
        }
        if bytes.len() as u64 > MAX_LINE || bytes.pop() != Some(b'\n') || bytes.contains(&b'\r') {
            return Err(invalid_reply("android_control_frame"));
        }
        String::from_utf8(bytes).map_err(|_| invalid_reply("android_control_encoding"))
    }

    async fn checked(&mut self, cmd: &str) -> TrailResult<String> {
        timeout(TIMEOUT, self.line(&format!("checked {cmd}"))).await.map_err(|_| disconnected())?
    }

    pub async fn reader_step(&mut self, cmd: &'static str) -> TrailResult<Option<String>> {
        let reply = self.checked(cmd).await?;
        match reply.as_str() {
            "failed error: no previous element"
            | "failed error: no next element"
            | "failed error: nothing to focus"
            | "failed error: the focused element is gone" => Ok(None),
            _ if reply.starts_with("failed ") => Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The simulated screen reader cannot perform that action on its current focus.",
            )
            .detail("reason", "reader_focus")),
            _ => reply
                .strip_prefix("ok ")
                .map(|s| Some(s.to_owned()))
                .ok_or_else(|| invalid_reply("android_reader_reply")),
        }
    }

    pub async fn command(&mut self, cmd: &str) -> TrailResult<String> {
        let reply = self.checked(cmd).await?;
        if reply.starts_with("failed ") {
            // Error text comes from the app or engine and may echo a path or input.
            let reason = match cmd {
                "stats" => "android_stats_failed",
                "ui tree" => "android_display_failed",
                "ui rev" => "android_revision_failed",
                "nodes tree ids" => "android_accessibility_structure_failed",
                _ if cmd.starts_with("ui find ") => "android_selector_failed",
                _ if cmd.starts_with("shot ") => "android_capture_failed",
                _ => "android_command_failed",
            };
            return Err(TrailError::new(
                TrailErrorCode::RunnerUnavailable,
                "The Android app instance could not complete the operation.",
            )
            .detail("reason", reason));
        }
        reply.strip_prefix("ok ").map(str::to_owned).ok_or_else(|| invalid_reply("android_control_reply"))
    }

    pub fn last_panel(&self) -> Option<trail_runtime::DevicePosture> {
        self.screen.as_ref().and_then(|(_, display)| display.geometry.posture())
    }

    pub fn invalidate_screen(&mut self) {
        self.screen = None;
    }

    pub async fn screen(&mut self) -> TrailResult<(u64, surface::Display)> {
        if let Some((revision, display)) = self.screen.clone()
            && surface::revision(self).await? == revision
        {
            return Ok((revision, display));
        }
        let next = if let Some(fold) = self.fold.clone() {
            fold.measure(self).await?
        } else {
            surface::display(&self.command("ui tree").await?)?
        };
        self.screen = Some(next.clone());
        Ok(next)
    }

    pub async fn into_network(mut self) -> TrailResult<BufReader<TcpStream>> {
        let reply = timeout(TIMEOUT, self.line("netwatch")).await.map_err(|_| disconnected())??;
        if reply != "ok netwatch" {
            return Err(trail_instance::unavailable("instance_network"));
        }
        Ok(self.io)
    }

    pub async fn into_audio(mut self) -> TrailResult<BufReader<TcpStream>> {
        let reply = timeout(TIMEOUT, self.line("audiowatch")).await.map_err(|_| disconnected())??;
        if reply != "ok audiowatch" {
            return Err(trail_instance::unavailable("instance_video_sound"));
        }
        Ok(self.io)
    }

    pub async fn into_video(mut self) -> TrailResult<BufReader<TcpStream>> {
        let reply = timeout(TIMEOUT, self.line("stream 80 h264 4000")).await.map_err(|_| disconnected())??;
        if reply != "ok stream h264" {
            return Err(trail_instance::unavailable("android_stream_codec"));
        }
        Ok(self.io)
    }

    /// The Back receipt only acknowledges the queue. Let the main loop dispatch the key and
    /// the task switch it can post, then read the actual foreground even on an animated screen.
    pub async fn back(&mut self, app: &str) -> TrailResult<trail_runtime::ApplicationSurface> {
        self.input("back").await?;
        let barrier = self.checked("settle 180 0 0").await.map_err(|error| {
            LOG.debug("Android Back delivery could not be confirmed", &[("error.code", LogValue::public(error.code))]);
            uncertain()
        })?;
        if barrier.starts_with("failed error: not settled after ") {
            LOG.debug("Android app still drawing after Back", &[]);
        } else if !barrier.starts_with("ok settled in ") {
            return Err(uncertain());
        }
        self.invalidate_screen();
        let bars = self.command("sysbars").await?;
        back_surface(app, &bars)
    }

    pub async fn tap(&mut self, x: u32, y: u32) -> TrailResult<()> {
        self.input(&format!("tap {x} {y}")).await
    }

    pub async fn input(&mut self, command: &str) -> TrailResult<()> {
        match self.command(command).await {
            Ok(reply) if reply == "ok" => Ok(()),
            Ok(_) => Err(uncertain()),
            Err(error) => {
                LOG.debug("Android input has no receipt", &[("error.code", LogValue::public(error.code))]);
                Err(uncertain())
            }
        }
    }

    // The process exits before the reply. Only observing the exit proves cleanup.
    pub async fn quit(&mut self) -> TrailResult<()> {
        timeout(TIMEOUT, self.send("quit")).await.map_err(|_| disconnected())?
    }
}

fn back_surface(app: &str, bars: &str) -> TrailResult<trail_runtime::ApplicationSurface> {
    use trail_runtime::ApplicationSurface;
    let mut hidden = bars.split_ascii_whitespace().filter_map(|v| v.strip_prefix("hidden="));
    match (hidden.next(), hidden.next()) {
        (Some("home"), None) => Ok(ApplicationSurface::Home),
        (Some("none"), None) => Ok(ApplicationSurface::Application(app.to_owned())),
        _ => Err(uncertain()),
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_runtime::ApplicationSurface;
    #[test]
    fn back_follows_the_engine_instead_of_guessing_from_an_empty_tree() {
        let app = "com.example.app";
        assert_eq!(
            back_surface(app, "status=50 nav=30 hidden=none").unwrap(),
            ApplicationSurface::Application(app.into())
        );
        assert_eq!(back_surface(app, "status=50 nav=30 hidden=home").unwrap(), ApplicationSurface::Home);
        for bars in ["", "hidden=none hidden=home", "hidden=lock", "hidden=other"] {
            assert!(back_surface(app, bars).is_err());
        }
    }
}
