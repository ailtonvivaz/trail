//! A dedicated authenticated channel switches from checked lines to big-endian video frames.
//! A still screen can be idle indefinitely. A partial packet cannot.
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt, BufReader};
use tokio::net::TcpStream;
use tokio::time::timeout;
use trail_base::TrailResult;
use trail_instance::{Frame, MAX_FRAME_BYTES, Video, disconnected, invalid_reply};
use trail_runtime::{ScreenGeometry, ScreenPixelSize};

use super::channel::Channel;

struct Feed {
    stream: BufReader<TcpStream>,
    geometry: ScreenGeometry,
}

pub(super) async fn open(channel: Channel, geometry: ScreenGeometry) -> TrailResult<Box<dyn Video>> {
    Ok(Box::new(Feed { stream: channel.into_video().await?, geometry }))
}

#[async_trait]
impl Video for Feed {
    async fn frame(&mut self) -> TrailResult<Frame> {
        packet(&mut self.stream, self.geometry).await
    }
}

pub(super) async fn packet(reader: &mut (impl AsyncRead + Unpin), geometry: ScreenGeometry) -> TrailResult<Frame> {
    let first = reader.read_u8().await.map_err(|_| disconnected())?;
    timeout(Duration::from_secs(2), async {
        let mut length = [first, 0, 0, 0];
        reader.read_exact(&mut length[1..]).await.map_err(|_| disconnected())?;
        let length = u32::from_be_bytes(length) as usize;
        // Width, height, presentation time, encoder duration, key-frame flag.
        const HEADER: usize = 4 + 4 + 8 + 4 + 1;
        if !(HEADER + 5..=HEADER + MAX_FRAME_BYTES).contains(&length) {
            return Err(invalid_reply("android_stream_length"));
        }
        let width = reader.read_u32().await.map_err(|_| disconnected())?;
        let height = reader.read_u32().await.map_err(|_| disconnected())?;
        let _presented = reader.read_u64().await.map_err(|_| disconnected())?;
        let _encoded = reader.read_u32().await.map_err(|_| disconnected())?;
        let key = reader.read_u8().await.map_err(|_| disconnected())?;
        // No viewport was requested. A resampled or resized frame needs a fresh negotiation.
        let size = ScreenPixelSize::new(i64::from(width), i64::from(height))?;
        if geometry.pixel_size != Some(size) || key > 1 {
            return Err(invalid_reply("android_stream_geometry"));
        }
        let mut annex_b = vec![0; length - HEADER];
        reader.read_exact(&mut annex_b).await.map_err(|_| disconnected())?;
        Ok(Frame { geometry, keyframe: key == 1, annex_b })
    })
    .await
    .map_err(|_| disconnected())?
}
