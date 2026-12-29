//! Video changes the connection's framing permanently. Keep the buffered reader from hello.
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::time::timeout;
use trail_base::TrailResult;
use trail_instance::{Drawing, Frame, MAX_FRAME_BYTES, Pacer, Video, disconnected, invalid_reply, unavailable};
use trail_runtime::{ScreenGeometry, ScreenPixelSize};

use super::{Inner, channel::Bridge, negotiate, surface};

const RATE: u8 = 30;

pub(crate) fn scale(hello: &Value) -> Option<u8> {
    if !hello["commands"].as_array()?.iter().any(|v| v == "stream") {
        return None;
    }
    let Some(scales) = hello.get("stream_scales") else {
        return Some(1);
    };
    let list = scales.as_array()?;
    [2, 1].into_iter().find(|&candidate| list.iter().any(|s| s == candidate))
}

#[derive(Deserialize)]
struct Header {
    codec: String,
    format: String,
    fps: u8,
    scale: u8,
    points: [f64; 2],
    pixels: [u32; 2],
}

fn header(value: Value, source: ScreenGeometry, scale: u8) -> TrailResult<ScreenGeometry> {
    let info: Header = serde_json::from_value(value).map_err(|_| invalid_reply("ios_stream_header"))?;
    let viewport = source.viewport_in_screen_points;
    if info.codec != "h264"
        || info.format != "annexb"
        || info.fps != RATE
        || info.scale != scale
        || info.points != [viewport.width, viewport.height]
        || info.pixels.contains(&0)
        || info.pixels != info.points.map(|v| (v * f64::from(scale)).round() as u32 & !1)
    {
        return Err(invalid_reply("ios_stream_geometry"));
    }
    let [w, h] = info.pixels;
    ScreenGeometry::new(
        viewport,
        Some(ScreenPixelSize::new(i64::from(w), i64::from(h))?),
        f64::from(scale),
        source.device_physical_orientation,
        None,
        None,
    )
}

struct Feed {
    bridge: Bridge,
    inner: Arc<Inner>,
    scale: u8,
    geometry: ScreenGeometry,
}

pub(super) async fn open(inner: Arc<Inner>) -> TrailResult<Box<dyn Video>> {
    match attach(inner.clone()).await {
        Err(error)
            if !inner.ended.is_cancelled()
                && matches!(error.detail_value("reason"), Some("instance_disconnected" | "engine_busy")) =>
        {
            // The previous encoder may still be releasing its channel. Rejoin once with
            // a new hello, validating the generation and the stream header again.
            super::LOG.debug(
                "Reopening the app video channel",
                &[("error.code", trail_logging::LogValue::public(error.code))],
            );
            tokio::select! {
                biased;
                _ = inner.ended.cancelled() => return Err(disconnected()),
                _ = inner.lease.clock.sleep_for(Duration::from_millis(80)) => {}
            }
            attach(inner).await
        }
        result => result,
    }
}

async fn attach(inner: Arc<Inner>) -> TrailResult<Box<dyn Video>> {
    let (mut bridge, hello) = negotiate(&inner.lease, &inner.driver).await?;
    let scale = scale(&hello).ok_or_else(|| unavailable("instance_video"))?;
    let target = &inner.lease.target;
    let reply = inner.observe_on(&mut bridge, "geometry", &json!({})).await?;
    let (geometry, _) = surface::geometry(&reply.value, None)?;
    let info = bridge.control(&inner.driver, target, "stream", "", json!({"fps":RATE,"scale":scale})).await?;
    let geometry = header(info.value, geometry, scale)?;
    if let Some(drawing) = &inner.drawing {
        drawing.request(Drawing::WATCHED);
    }
    Ok(Box::new(Feed { bridge, inner, scale, geometry }))
}

impl Drop for Feed {
    fn drop(&mut self) {
        if let Some(drawing) = &self.inner.drawing {
            drawing.request(Drawing::UNWATCHED);
        }
    }
}

/// The rate belongs to the control channel: after its header, the video channel carries only pictures.
struct Pace(Arc<Inner>);

#[async_trait]
impl Pacer for Pace {
    async fn pace(&self, maximum_per_second: Option<u8>) -> TrailResult<()> {
        let rate = maximum_per_second.unwrap_or(0);
        let reply = self.0.exchange("stream_rate", "", json!({"fps":rate})).await?;
        if reply.value["fps"] != rate {
            return Err(invalid_reply("ios_stream_rate"));
        }
        match &self.0.drawing {
            Some(drawing) => drawing.set(Drawing::for_video(maximum_per_second)).await,
            None => Ok(()),
        }
    }
}

#[async_trait]
impl Video for Feed {
    fn retired(&self) -> bool {
        self.inner.ended.is_cancelled()
    }

    fn pacer(&self) -> Option<Arc<dyn Pacer>> {
        let commands = self.inner.hello["commands"].as_array()?;
        commands.iter().any(|name| name == "stream_rate").then(|| Arc::new(Pace(self.inner.clone())) as Arc<dyn Pacer>)
    }

    async fn frame(&mut self) -> TrailResult<Frame> {
        let (keyframe, annex_b) = tokio::select! {
            biased;
            _ = self.inner.ended.cancelled() => return Err(disconnected()),
            result = packet(&mut self.bridge.output) => result?,
        };
        if keyframe {
            let geometry = self.inner.exchange("geometry", "", json!({})).await?;
            let (current, _) = surface::geometry(&geometry.value, None)?;
            let view = current.viewport_in_screen_points;
            let pixels = [view.width, view.height].map(|p| (p * f64::from(self.scale)).round() as u32 & !1);
            self.geometry = ScreenGeometry::new(
                view,
                Some(ScreenPixelSize::new(pixels[0].into(), pixels[1].into())?),
                self.scale.into(),
                current.device_physical_orientation,
                None,
                None,
            )?;
        }
        Ok(Frame { geometry: self.geometry, keyframe, annex_b })
    }
}

pub(super) async fn packet(reader: &mut (impl AsyncRead + Unpin)) -> TrailResult<(bool, Vec<u8>)> {
    let first = reader.read_u8().await.map_err(|_| disconnected())?;
    timeout(Duration::from_secs(2), async {
        let mut length = [first, 0, 0, 0];
        reader.read_exact(&mut length[1..]).await.map_err(|_| disconnected())?;
        let length = u32::from_le_bytes(length) as usize;
        let key = reader.read_u8().await.map_err(|_| disconnected())?;
        let seconds = reader.read_f64_le().await.map_err(|_| disconnected())?;
        if !(5..=MAX_FRAME_BYTES).contains(&length) || key > 1 || !seconds.is_finite() || seconds < 0. {
            return Err(invalid_reply("ios_stream_packet"));
        }
        let mut buffer = vec![0; length];
        reader.read_exact(&mut buffer).await.map_err(|_| disconnected())?;
        if !buffer.starts_with(&[0, 0, 0, 1]) {
            return Err(invalid_reply("ios_stream_start"));
        }
        Ok((key == 1, buffer))
    })
    .await
    .map_err(|_| disconnected())?
}
