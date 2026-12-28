//! Separate authenticated readers for network events and detail reads. Neither
//! shares the channel that serializes touch input and accessibility snapshots.
use crate::{Channel, Control, LOG, Running, lifecycle};
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use std::time::{Duration, SystemTime};
use tokio::io::{AsyncBufReadExt, AsyncReadExt};
use trail_base::TrailResult;
use trail_instance::{
    disconnected, invalid_reply,
    traffic::{Exchange, Message},
};
use trail_logging::LogValue;
use trail_tools::{AppTrafficReader, AppTrafficSink};

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Summary {
    id: u64,
    t: u64,
    method: String,
    url: String,
    status: u16,
    ms: u64,
    req_bytes: i64,
    resp_bytes: i64,
    #[serde(default)]
    url_cut: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Detail {
    id: u64,
    method: String,
    url: String,
    status: u16,
    req_headers: Vec<[String; 2]>,
    resp_headers: Vec<[String; 2]>,
    req_body: String,
    resp_body: String,
    req_cut: bool,
    resp_cut: bool,
}

fn message(size: i64, headers: Vec<[String; 2]>, content: &str, cut: bool) -> TrailResult<Message> {
    let mut msg = Message { byte_count: (size >= 0).then_some(size), ..Default::default() };
    for [name, value] in headers {
        let name = name.to_ascii_lowercase();
        if name.is_empty()
            || name.len() > 256
            || value.len() > 16384
            || name.chars().any(char::is_control)
            || value.contains(['\r', '\n', '\0'])
        {
            continue;
        }
        if matches!(name.as_str(), "cookie" | "set-cookie" | "authorization" | "proxy-authorization" | "x-api-key") {
            continue;
        }
        msg.headers.entry(name).or_default().push(value);
    }
    if !content.is_empty() && size > 0 {
        let preview = STANDARD.decode(content).map_err(|_| invalid_reply("android_http_body"))?;
        if preview.len() as i64 <= size && (!cut || (preview.len() as i64) < size) {
            msg.preview = preview;
        }
    }
    Ok(msg)
}

impl Summary {
    fn finish(self, detail: Option<Detail>) -> TrailResult<Exchange> {
        if self.id == 0
            || self.id >= 1_000_000_000_000_000_000
            || self.t > 253_402_300_799_999
            || self.ms > 86_400_000
            || self.req_bytes < -1
            || self.resp_bytes < -1
            || self.method.chars().any(char::is_control)
            || self.url.chars().any(char::is_control)
            || (self.status != 0 && !(100..=599).contains(&self.status))
        {
            return Err(invalid_reply("android_http_summary"));
        }
        let (url, request, response) = if let Some(full) = detail {
            if self.id != full.id
                || self.method != full.method
                || self.status != full.status
                || if self.url_cut {
                    !full.url.starts_with(self.url.trim_end_matches('…'))
                } else {
                    self.url != full.url
                }
                || full.url.chars().any(char::is_control)
            {
                return Err(invalid_reply("android_http_detail"));
            }
            let request = message(self.req_bytes, full.req_headers, &full.req_body, full.req_cut)?;
            let response = message(self.resp_bytes, full.resp_headers, &full.resp_body, full.resp_cut)?;
            (Some(full.url), request, response)
        } else {
            (
                (!self.url_cut).then_some(self.url),
                message(self.req_bytes, vec![], "", false)?,
                message(self.resp_bytes, vec![], "", false)?,
            )
        };
        let started = SystemTime::UNIX_EPOCH
            .checked_add(Duration::from_millis(self.t))
            .ok_or_else(|| invalid_reply("android_http_time"))?;
        Ok(Exchange {
            method: self.method,
            url,
            request,
            response,
            started,
            elapsed: Duration::from_millis(self.ms),
            status: (self.status != 0).then_some(self.status.into()),
            failed: self.status == 0,
        })
    }
}

async fn read_summary(channel: &mut Channel, line: &[u8]) -> TrailResult<Exchange> {
    let summary: Summary = serde_json::from_slice(line).map_err(|_| invalid_reply("android_http_summary"))?;
    let detail = match channel.command(&format!("network detail {}", summary.id)).await {
        Ok(text) => Some(serde_json::from_str(&text).map_err(|_| invalid_reply("android_http_detail"))?),
        Err(error) if error.detail_value("reason") == Some("android_command_failed") => {
            LOG.debug("Android HTTP details are no longer retained", &[]);
            None
        }
        Err(error) => return Err(error),
    };
    summary.finish(detail)
}

#[derive(Default)]
pub(crate) struct Support {
    pub traffic: bool,
    pub connectivity: bool,
}

pub(crate) async fn available(running: &Running, port: u16) -> Support {
    let probe = async {
        let mut channel = lifecycle::connect(&running.journal, port).await?;
        let connectivity = match status(&mut channel).await {
            Ok(false) => true,
            Ok(true) => false,
            Err(error) => {
                LOG.debug("App connectivity control is unavailable", &[("error.code", LogValue::public(error.code))]);
                false
            }
        };
        channel.into_network().await?;
        Ok::<_, trail_base::TrailError>(Support { traffic: true, connectivity })
    }
    .await;
    match probe {
        Ok(support) => support,
        Err(error) => {
            LOG.debug("The Android instance has no HTTP event source", &[("error.code", LogValue::public(error.code))]);
            Support::default()
        }
    }
}

pub(super) async fn open(control: &Control, sink: AppTrafficSink) -> TrailResult<AppTrafficReader> {
    let running = &control.running;
    let mut events = lifecycle::connect(&running.journal, control.port).await?.into_network().await?;
    let mut details = lifecycle::connect(&running.journal, control.port).await?;
    let ended = running.ended.clone();
    let connectivity = control.network.connectivity.then(|| {
        Box::new(Connectivity {
            journal: running.journal.clone(),
            port: control.port,
            ended: ended.clone(),
            channel: None,
        }) as Box<dyn trail_tools::AppConnectivity>
    });
    Ok(AppTrafficReader {
        connectivity,
        events: Box::pin(async move {
            let mut line = Vec::new();
            loop {
                line.clear();
                let mut input = (&mut events).take(65537);
                let count = tokio::select! {
                    biased;
                    _=ended.cancelled()=>break,
                    result=input.read_until(b'\n', &mut line)=>result.map_err(|_|disconnected())?,
                };
                if count == 0 || count > 65536 || line.last() != Some(&b'\n') {
                    return Err(disconnected());
                }
                match read_summary(&mut details, &line).await.and_then(|exchange| exchange.publish(&sink)) {
                    Ok(()) => {}
                    Err(error) if error.detail_value("reason") == Some("instance_disconnected") => return Err(error),
                    Err(error) => {
                        LOG.debug("Dropped an invalid HTTP exchange", &[("error.code", LogValue::public(error.code))]);
                        (sink.dropped)(1).await;
                    }
                }
            }
            Ok(())
        }),
    })
}

// The selected profile is independent of the app's Wi-Fi and cellular switches.
// The native loopback exception is unaffected by this profile.
fn selected(response: &str) -> TrailResult<bool> {
    let Some((profile, _)) = response.split_once(';') else {
        return Err(invalid_reply("android_connectivity"));
    };
    // --network-inspect records only in memory. Refuse a replay, an
    // externally configured recording or a different shaping profile.
    match profile.strip_prefix("network: capturing for the flight recorder (in memory), ") {
        Some("online" | "offline (Wi-Fi and mobile data are off)") => Ok(false),
        Some("offline") => Ok(true),
        _ => Err(invalid_reply("android_connectivity")),
    }
}

async fn status(channel: &mut Channel) -> TrailResult<bool> {
    selected(&channel.command("network status").await?)
}

struct Connectivity {
    journal: crate::storage::Journal,
    port: u16,
    ended: tokio_util::sync::CancellationToken,
    channel: Option<Channel>,
}

#[async_trait::async_trait]
impl trail_tools::AppConnectivity for Connectivity {
    async fn offline(&mut self, set: Option<bool>) -> TrailResult<bool> {
        if self.ended.is_cancelled() {
            return Err(disconnected());
        }
        let mut channel = match self.channel.take() {
            Some(channel) => channel,
            None => lifecycle::connect(&self.journal, self.port).await?,
        };
        if let Some(offline) = set {
            let command = if offline { "network offline" } else { "network online" };
            let reply = channel.command(command).await?;
            if !matches!(
                (offline, reply.as_str()),
                (true, "network: offline")
                    | (false, "network: online" | "network: offline (Wi-Fi and mobile data are off)")
            ) {
                return Err(invalid_reply("android_connectivity_update"));
            }
        }
        let offline = status(&mut channel).await?;
        if set.is_some_and(|requested| requested != offline) {
            return Err(invalid_reply("android_connectivity_readback"));
        }
        self.channel = Some(channel);
        Ok(offline)
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    #[test]
    fn app_connectivity_recognizes_only_the_selected_offline_override() {
        let recording = "network: capturing for the flight recorder (in memory), ";
        assert!(selected(&format!("{recording}offline; wifi on, not connected (offline); mobile data off")).unwrap());
        assert!(!selected(&format!("{recording}online; 2 connections relayed; wifi on")).unwrap());
        assert!(!selected(&format!("{recording}offline (Wi-Fi and mobile data are off); wifi off")).unwrap());
        for invalid in [
            "network: offline",
            "network: live, online; wifi on",
            "network: off (no --network option); network offline|3g; wifi on",
            "network: capturing for the flight recorder (in memory), 3g; wifi on",
            "network: capturing for the flight recorder (in memory), online extra; wifi on",
        ] {
            assert!(selected(invalid).is_err())
        }
    }

    #[test]
    fn bounded_content_and_metadata_omit_credentials() {
        let headers = vec![["Set-Cookie".into(), "ignored".into()], ["Content-Type".into(), "text/plain".into()]];
        let body = message(8, headers, "dGVzdA==", true).unwrap();
        assert_eq!(body.headers.len(), 1);
        assert_eq!(body.byte_count, Some(8));
        assert_eq!(body.preview, b"test");
        assert_eq!(message(-1, vec![], "", true).unwrap().byte_count, None);
    }
}
