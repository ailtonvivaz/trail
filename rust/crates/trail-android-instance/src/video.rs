//! A dedicated authenticated channel switches from checked lines to big-endian video frames.
//! A still screen can be idle indefinitely. A partial packet cannot.
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt, BufReader, ReadHalf, WriteHalf};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio::time::timeout;
use trail_base::TrailResult;
use trail_instance::{Frame, MAX_FRAME_BYTES, Pacer, Video, disconnected, invalid_reply};
use trail_runtime::{ScreenGeometry, ScreenPixelSize};

use super::channel::Channel;
use super::drawing::{Drawing, UNWATCHED, WATCHED};

type Panels = tokio::sync::watch::Receiver<Option<ScreenGeometry>>;

struct Feed {
    panels: Option<Panels>,
    stream: ReadHalf<BufReader<TcpStream>>,
    pace: Arc<Pace>,
    geometry: ScreenGeometry,
}

impl Drop for Feed {
    fn drop(&mut self) {
        self.pace.drawing.release();
    }
}

struct Pace {
    /// The engine reads the pace on the video channel itself and does not answer it.
    stream: Mutex<WriteHalf<BufReader<TcpStream>>>,
    drawing: Arc<Drawing>,
}

/// The shortest time between two pictures, in the engine's milliseconds.
fn pace_line(maximum_per_second: Option<u8>) -> String {
    let rate = maximum_per_second.unwrap_or(WATCHED).clamp(1, WATCHED);
    format!("pace {}\n", 1000 / u16::from(rate))
}

/// The app draws at least as often as its video needs.
fn drawing_rate(maximum_per_second: Option<u8>) -> u8 {
    if maximum_per_second.is_some_and(|rate| rate <= UNWATCHED) { UNWATCHED } else { WATCHED }
}

#[async_trait]
impl Pacer for Pace {
    async fn pace(&self, maximum_per_second: Option<u8>) -> TrailResult<()> {
        let line = pace_line(maximum_per_second);
        self.stream.lock().await.write_all(line.as_bytes()).await.map_err(|_| disconnected())?;
        self.drawing.set(drawing_rate(maximum_per_second)).await
    }
}

pub(super) async fn open(
    channel: Channel,
    geometry: ScreenGeometry,
    panels: Option<Panels>,
    drawing: Arc<Drawing>,
) -> TrailResult<Box<dyn Video>> {
    let (stream, writer) = tokio::io::split(channel.into_video().await?);
    let feed = Feed { stream, pace: Arc::new(Pace { stream: Mutex::new(writer), drawing }), geometry, panels };
    feed.pace.pace(None).await?;
    Ok(Box::new(feed))
}

#[async_trait]
impl Video for Feed {
    async fn frame(&mut self) -> TrailResult<Frame> {
        let frame = read_packet(&mut self.stream, self.geometry, self.panels.as_mut()).await?;
        self.geometry = frame.geometry;
        Ok(frame)
    }

    fn pacer(&self) -> Option<Arc<dyn Pacer>> {
        Some(self.pace.clone())
    }
}

#[cfg(test)]
pub(super) async fn packet(reader: &mut (impl AsyncRead + Unpin), geometry: ScreenGeometry) -> TrailResult<Frame> {
    read_packet(reader, geometry, None).await
}

async fn read_packet(
    reader: &mut (impl AsyncRead + Unpin),
    geometry: ScreenGeometry,
    panels: Option<&mut Panels>,
) -> TrailResult<Frame> {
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
        // Rotation can replace the codec configuration before the control receipt arrives.
        // A hinge may replace the whole panel. Only accept a new shape on a key frame,
        // after the control channel has independently measured the app's new viewport.
        let size = ScreenPixelSize::new(i64::from(width), i64::from(height))?;
        if key > 1 {
            return Err(invalid_reply("android_stream_keyframe"));
        }
        let geometry = if geometry.pixel_size == Some(size) {
            geometry
        } else if key == 1
            && let Some(panels) = panels
        {
            let measured =
                panels.wait_for(|g| g.is_some_and(|v| v.pixel_size == Some(size))).await.map_err(|_| disconnected())?;
            measured.ok_or_else(disconnected)?
        } else if key == 1
            && geometry.pixel_size.is_some_and(|old| old.width == size.height && old.height == size.width)
        {
            let rect = geometry.viewport_in_screen_points;
            let orientation = if height >= width {
                trail_runtime::DevicePhysicalOrientation::Portrait
            } else {
                trail_runtime::DevicePhysicalOrientation::LandscapeRight
            };
            ScreenGeometry::new(
                trail_runtime::ScreenRect::new(0., 0., rect.height, rect.width)?,
                Some(size),
                geometry.scale,
                Some(orientation),
                None,
                None,
            )?
        } else {
            return Err(invalid_reply("android_stream_geometry"));
        };
        let mut annex_b = vec![0; length - HEADER];
        reader.read_exact(&mut annex_b).await.map_err(|_| disconnected())?;
        Ok(Frame { geometry, keyframe: key == 1, annex_b })
    })
    .await
    .map_err(|_| disconnected())?
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use crate::surface::display;

    #[test]
    fn a_rate_becomes_the_shortest_time_between_pictures() {
        assert_eq!(pace_line(Some(1)), "pace 1000\n");
        assert_eq!(pace_line(Some(60)), "pace 16\n");
        assert_eq!(pace_line(None), "pace 16\n");
        assert_eq!([Some(1), Some(30), Some(31), None].map(drawing_rate), [UNWATCHED, UNWATCHED, WATCHED, WATCHED]);
    }

    #[tokio::test]
    async fn a_panel_switch_requires_the_control_reading_and_a_keyframe() {
        let inner = display(r#"{"rev":1,"display":{"width":1968,"height":2184,"density":2.625}}"#).unwrap().1.geometry;
        let cover = display(r#"{"rev":2,"display":{"width":1078,"height":2520,"density":2.625}}"#).unwrap().1.geometry;
        let (tx, mut rx) = tokio::sync::watch::channel(Some(inner));
        let mut bytes = 26_u32.to_be_bytes().to_vec();
        bytes.extend(1078_u32.to_be_bytes());
        bytes.extend(2520_u32.to_be_bytes());
        bytes.extend([0u8; 12]);
        bytes.extend([1, 0, 0, 0, 1, 0x65]);
        assert!(packet(&mut bytes.as_slice(), inner).await.is_err());
        tx.send_replace(Some(cover));
        let frame = read_packet(&mut bytes.as_slice(), inner, Some(&mut rx)).await.unwrap();
        assert_eq!(frame.geometry, cover);
        bytes[24] = 0;
        assert!(read_packet(&mut bytes.as_slice(), inner, Some(&mut rx)).await.is_err());
        bytes[24] = 1;
        tx.send_replace(Some(inner));
        drop(tx);
        assert!(read_packet(&mut bytes.as_slice(), inner, Some(&mut rx)).await.is_err());
    }
}
