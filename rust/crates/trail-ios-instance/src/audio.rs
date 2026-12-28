//! A recording owns its cursor and its control channel. The initial position comes
//! from the generation's current tail, never from a video recorded earlier.
use std::{sync::Arc, time::Duration};

use async_trait::async_trait;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use trail_base::TrailResult;
use trail_instance::{
    audio::{Output, Packet, Source},
    disconnected, invalid_reply, unavailable,
};

use super::{Active, Bridge, Inner, negotiate};

pub(super) fn available(hello: &Value) -> bool {
    hello["offline"] == true
        && hello["can_drive"] == true
        && hello["capture_audio"] == true
        && hello["fidelity"]["audio_output"] == "partial"
        && hello["commands"].as_array().is_some_and(|commands| {
            ["audio_output", "audio_samples"].iter().all(|name| commands.iter().any(|cmd| cmd == name))
        })
}

#[derive(Deserialize)]
struct Status {
    source: String,
    encoding: String,
    channels: u8,
    latest: u64,
    oldest: u64,
    dropped: u64,
    skipped: u64,
}

impl Status {
    fn parse(value: Value) -> TrailResult<Self> {
        let invalid = || invalid_reply("audio_output");
        let s: Status = serde_json::from_value(value).map_err(|_| invalid())?;
        if s.source != "av_audio_engine"
            || s.encoding != "pcm_s16le"
            || s.channels != 1
            || s.oldest != if s.latest == 0 { 0 } else { s.latest.saturating_sub(127).max(1) }
        {
            return Err(invalid());
        }
        Ok(s)
    }
}

#[derive(Deserialize)]
struct Page {
    after: u64,
    next: u64,
    more: bool,
    lost: u64,
    packets: Vec<Sample>,
}

#[derive(Deserialize)]
struct Sample {
    id: u64,
    stream: u64,
    captured_seconds: f64,
    sample_rate: u32,
    frames: u16,
    pcm: String,
}

fn decode(value: Value, cursor: u64) -> TrailResult<(Vec<Packet>, u64, bool)> {
    let invalid = || invalid_reply("audio_samples");
    let page: Page = serde_json::from_value(value).map_err(|_| invalid())?;
    if page.after != cursor
        || page.packets.len() > 16
        || page.lost != 0
        || (page.more && page.packets.is_empty())
        || cursor.checked_add(page.packets.len() as u64) != Some(page.next)
    {
        return Err(invalid());
    }
    let mut packets = Vec::with_capacity(page.packets.len());
    for (i, sample) in page.packets.into_iter().enumerate() {
        if sample.id != cursor + i as u64 + 1
            || sample.stream == 0
            || !matches!(sample.sample_rate, 44100 | 48000)
            || !(1..=1024).contains(&sample.frames)
            || sample.pcm.len() > 2732
            || !sample.captured_seconds.is_finite()
            || sample.captured_seconds <= 0.
        {
            return Err(invalid());
        }
        let nanos = Duration::try_from_secs_f64(sample.captured_seconds).map_err(|_| invalid())?.as_nanos();
        let pcm = STANDARD.decode(sample.pcm).map_err(|_| invalid())?;
        if pcm.len() != 2 * usize::from(sample.frames) {
            return Err(invalid());
        }
        packets.push(Packet {
            stream: sample.stream,
            host_nanoseconds: u64::try_from(nanos).map_err(|_| invalid())?,
            sample_rate: sample.sample_rate,
            channels: 1,
            pcm,
        });
    }
    Ok((packets, page.next, page.more))
}

struct Generation {
    inner: Arc<Inner>,
    channel: Bridge,
    baseline: Status,
    cursor: u64,
}

impl Generation {
    async fn connect(inner: Arc<Inner>, replacement: bool) -> TrailResult<Self> {
        let (mut channel, hello) = negotiate(&inner.lease, &inner.driver).await?;
        if !available(&hello) {
            return Err(unavailable("instance_video_sound"));
        }
        let response = channel.control(&inner.driver, &inner.lease.target, "audio_output", "", json!({})).await?;
        let baseline = Status::parse(response.value)?;
        // A replacement was launched within the video, so its first packet belongs to it.
        let cursor = if replacement { 0 } else { baseline.latest };
        Ok(Self { inner, channel, baseline, cursor })
    }

    async fn read(&mut self, output: &mut Output) -> TrailResult<bool> {
        let args = json!({"after":self.cursor, "limit":16});
        let reply =
            self.channel.control(&self.inner.driver, &self.inner.lease.target, "audio_samples", "", args).await?;
        let (packets, cursor, more) = decode(reply.value, self.cursor)?;
        for packet in packets {
            output.submit(packet)?;
        }
        self.cursor = cursor;
        Ok(more)
    }

    async fn finish(mut self) -> TrailResult<()> {
        let reply =
            self.channel.control(&self.inner.driver, &self.inner.lease.target, "audio_output", "", json!({})).await?;
        let end = Status::parse(reply.value)?;
        if end.latest < self.cursor || end.dropped != self.baseline.dropped || end.skipped != self.baseline.skipped {
            return Err(invalid_reply("app_audio_incomplete"));
        }
        Ok(())
    }
}

struct Feed {
    active: Arc<Active>,
    source: Generation,
}

pub(super) async fn open(active: Arc<Active>) -> TrailResult<Box<dyn Source>> {
    let inner = active.current.read().await.clone();
    let source = Generation::connect(inner, false).await?;
    Ok(Box::new(Feed { active, source }))
}

#[async_trait]
impl Source for Feed {
    async fn record(self: Box<Self>, output: &mut Output, stop: CancellationToken) -> TrailResult<()> {
        let Feed { active, mut source } = *self;
        loop {
            let closing = stop.is_cancelled();
            let ended = source.inner.ended.clone();
            let result = tokio::select! {
                biased;
                _ = active.ended.cancelled() => return Err(disconnected()),
                _ = ended.cancelled() => Err(disconnected()),
                result = source.read(output) => result,
            };
            match result {
                Err(error) if ended.is_cancelled() && !active.ended.is_cancelled() && !closing => {
                    super::LOG.debug(
                        "Reattaching app sound after relaunch",
                        &[("error.code", trail_logging::LogValue::public(error.code))],
                    );
                    drop(source);
                    source = Generation::connect(active.current.read().await.clone(), true).await?;
                }
                Err(error) => return Err(error),
                Ok(true) => continue,
                Ok(false) if closing => return source.finish().await,
                Ok(false) => {
                    // The engine exposes paged PCM. Drain while recording only, on this
                    // independent bridge, with a final page when the recorder stops.
                    tokio::select! {
                        _ = ended.cancelled() => {}
                        _ = stop.cancelled() => {}
                        _ = source.inner.lease.clock.sleep_for(Duration::from_millis(45)) => {}
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_the_opted_in_driver_can_supply_app_audio() {
        let hello = json!({"can_drive":true, "offline":true, "capture_audio":true,
            "fidelity":{"audio_output":"partial"}, "commands":["audio_output","audio_samples"]});
        assert!(available(&hello));
        for key in ["can_drive", "offline", "capture_audio", "fidelity", "commands"] {
            let mut invalid = hello.clone();
            invalid[key] = Value::Null;
            assert!(!available(&invalid));
        }
        let mut invalid = hello;
        invalid["commands"] = json!(["audio_samples"]);
        assert!(!available(&invalid));
    }

    #[test]
    fn audio_cursor_format_and_packet_lengths_are_checked_before_any_sample_is_written() {
        let status = json!({"source":"av_audio_engine", "encoding":"pcm_s16le", "channels":1,
            "oldest":4, "latest":131, "dropped":0, "skipped":0});
        assert_eq!(Status::parse(status).unwrap().latest, 131);
        let page = json!({"after":131,"next":132,"more":false,"lost":0,"packets":[
            {"id":132,"stream":1,"captured_seconds":1234.125,"sample_rate":48000,"frames":2,"pcm":"AID/fw=="}]});
        let (packets, next, more) = decode(page.clone(), 131).unwrap();
        assert!(!more);
        assert_eq!(next, 132);
        assert_eq!(packets[0].pcm, [0, 128, 255, 127]);
        assert_eq!(packets[0].host_nanoseconds, 1_234_125_000_000);
        assert!(decode(page.clone(), 130).is_err());
        for (pointer, value) in [
            ("/lost", json!(1)),
            ("/next", json!(139)),
            ("/packets/0/id", json!(129)),
            ("/packets/0/frames", json!(3)),
            ("/packets/0/pcm", json!("?")),
            ("/packets/0/captured_seconds", json!(-20)),
            ("/packets/0/sample_rate", json!(1)),
        ] {
            let mut bad = page.clone();
            *bad.pointer_mut(pointer).unwrap() = value;
            assert!(decode(bad, 131).is_err());
        }
    }
}
