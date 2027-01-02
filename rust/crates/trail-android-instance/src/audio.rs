//! AudioTrack output arrives on a separate authenticated control connection. Dropping
//! it removes the listener. Only Trail routes audio to the selected output.
use async_trait::async_trait;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::net::TcpStream;
use tokio_util::sync::CancellationToken;
use trail_base::TrailResult;
use trail_instance::{
    audio::{Output, Packet, Source},
    disconnected, invalid_reply,
};

use crate::channel::Channel;

// 20 ms of stereo PCM16 at up to 192 kHz, in base64 plus the header.
const MAX_LINE: usize = 20_480 + 128;

struct Feed {
    channel: BufReader<TcpStream>,
    ended: CancellationToken,
}

pub(super) async fn open(channel: Channel, ended: CancellationToken) -> TrailResult<Box<dyn Source>> {
    Ok(Box::new(Feed { channel: channel.into_audio().await?, ended }))
}

fn decode(line: &[u8], now_micros: u64, host: u64) -> TrailResult<Packet> {
    let invalid = || invalid_reply("android_audio_packet");
    let line = std::str::from_utf8(line).map_err(|_| invalid())?;
    let mut fields = line.split(' ');
    if fields.next() != Some("u") {
        return Err(invalid());
    }
    let mut number = || fields.next().and_then(|s| s.parse::<u64>().ok()).ok_or_else(invalid);
    let presented = number()?;
    let stream = number()?;
    let rate = number()?;
    let channels = number()?;
    if !matches!(channels, 1 | 2)
        || !(8000..=192_000).contains(&rate)
        || stream == 0
        || presented.abs_diff(now_micros) > 5_000_000
    {
        return Err(invalid());
    }
    let payload = fields.next().ok_or_else(invalid)?;
    if payload.len() > MAX_LINE || fields.next().is_some() {
        return Err(invalid());
    }
    let pcm = STANDARD.decode(payload).map_err(|_| invalid())?;
    let stride = 2 * channels as usize;
    if pcm.is_empty() || !pcm.len().is_multiple_of(stride) || pcm.len() / stride > rate as usize / 50 {
        return Err(invalid());
    }
    let stamp = i128::from(host) + (i128::from(presented) - i128::from(now_micros)) * 1000;
    Ok(Packet {
        stream,
        host_nanoseconds: u64::try_from(stamp).map_err(|_| invalid())?,
        sample_rate: rate as u32,
        channels: channels as u32,
        pcm,
    })
}

#[async_trait]
impl Source for Feed {
    async fn record(mut self: Box<Self>, output: &mut dyn Output, stop: CancellationToken) -> TrailResult<()> {
        let mut line = Vec::new();
        loop {
            line.clear();
            let mut reader = (&mut self.channel).take(MAX_LINE as u64 + 1);
            tokio::select! {
                biased;
                _ = stop.cancelled() => return Ok(()),
                _ = self.ended.cancelled() => return Err(disconnected()),
                read = reader.read_until(b'\n', &mut line) => {
                    if read.map_err(|_| disconnected())? == 0 {
                        return Err(disconnected());
                    }
                }
            }
            if line.len() > MAX_LINE || line.pop() != Some(b'\n') {
                return Err(invalid_reply("android_audio_frame"));
            }
            let wall = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|_| invalid_reply("audio_clock"))?;
            let now = u64::try_from(wall.as_micros()).map_err(|_| invalid_reply("audio_clock"))?;
            let packet = decode(&line, now, output.host_nanoseconds())?;
            output.submit(packet)?;
        }
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn audio_uses_the_first_samples_play_time_and_refuses_unknown_or_oversized_frames() {
        let packet = decode(b"u 12000 4 48000 2 AID/fw==", 10_000, 1_000_000).unwrap();
        assert_eq!(packet.host_nanoseconds, 3_000_000);
        assert_eq!((packet.stream, packet.channels, packet.sample_rate), (4, 2, 48000));
        assert_eq!(packet.pcm, [0, 128, 255, 127]);
        let delayed = decode(b"u 9500 4 44100 1 AAA=", 10_000, 1_000_000).unwrap();
        assert_eq!(delayed.host_nanoseconds, 500_000);
        for line in [
            "o 9000 4 48000 2 AID/fw==",
            "u 9500 4 44100 2 AAA=",
            "u 9100 4 44100 0 AAA=",
            "u 9000 0 48000 2 AID/fw==",
            "u 9000 4 44100 1 ?",
            "u 9500 4 0 1 AAA=",
            "u 18446744073709551615 4 44100 1 AAA=",
            "u 9000 4 48000 2 AID/fw== x",
        ] {
            assert!(decode(line.as_bytes(), 10_000, 1_000_000).is_err());
        }
        let long = format!("u 9500 1 8000 1 {}", STANDARD.encode([0; 322]));
        assert!(decode(long.as_bytes(), 10_000, 1_000_000).is_err());
    }
}
