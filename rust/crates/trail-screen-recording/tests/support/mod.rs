//! A scripted screen stream, a hand-built H.264 parameter set and a reader of MP4 boxes.

#![allow(dead_code, reason = "each test crate uses its own part")]

use std::collections::VecDeque;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use bytes::Bytes;
use tokio::sync::Notify;
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, PlatformScreenStreamSubscription, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent,
    ScreenStreamFormat, ScreenStreamTerminal,
};

pub const BASE: u64 = 1_000_000_000;

/// Monotonic capture time of frame `index`, ~30 fps apart.
pub fn time(index: u64) -> u64 {
    BASE + index * 33_000_000
}

struct BitWriter {
    bytes: Vec<u8>,
    used: u32,
}

impl BitWriter {
    fn bit(&mut self, value: u64) {
        if self.used.is_multiple_of(8) {
            self.bytes.push(0);
        }
        if let Some(last) = self.bytes.last_mut() {
            *last |= (value as u8) << (7 - self.used % 8);
        }
        self.used += 1;
    }

    fn bits(&mut self, value: u64, count: u32) {
        for shift in (0..count).rev() {
            self.bit((value >> shift) & 1);
        }
    }

    fn ue(&mut self, value: u64) {
        let code = value + 1;
        let length = 64 - code.leading_zeros();
        self.bits(0, length - 1);
        self.bits(code, length);
    }
}

/// An `avcC` record (4-byte NAL lengths) of a Baseline stream of `width` x `height`, both even.
pub fn avcc(width: u64, height: u64) -> Bytes {
    let (columns, rows) = (width.div_ceil(16), height.div_ceil(16));
    let mut writer = BitWriter { bytes: vec![0x67, 66, 0xC0, 30], used: 0 };
    writer.ue(0); // seq_parameter_set_id
    writer.ue(0); // log2_max_frame_num_minus4
    writer.ue(2); // pic_order_cnt_type
    writer.ue(1); // max_num_ref_frames
    writer.bit(0);
    writer.ue(columns - 1);
    writer.ue(rows - 1);
    writer.bit(1); // frame_mbs_only_flag
    writer.bit(1); // direct_8x8_inference_flag
    let (right, bottom) = ((columns * 16 - width) / 2, (rows * 16 - height) / 2);
    let cropped = right > 0 || bottom > 0;
    writer.bit(u64::from(cropped));
    if cropped {
        writer.ue(0);
        writer.ue(right);
        writer.ue(0);
        writer.ue(bottom);
    }
    writer.bit(0); // vui_parameters_present_flag
    writer.bit(1); // rbsp_stop_one_bit
    let sps = writer.bytes;
    let mut record = vec![1, 66, 0xC0, 30, 0xFF, 0xE1, 0, sps.len() as u8];
    record.extend(sps);
    record.extend([1, 0, 4, 0x68, 0xCE, 0x3C, 0x80]);
    record.into()
}

/// The access unit of frame `index`: one NAL unit behind its length.
pub fn unit(index: u64) -> Bytes {
    let header = if index == 0 { 0x65 } else { 0x41 };
    vec![0, 0, 0, 3, header, 0x88, index as u8].into()
}

pub fn geometry(width: i64, height: i64) -> ScreenGeometry {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, width as f64, height as f64).unwrap(),
        Some(ScreenPixelSize::new(width, height).unwrap()),
        1.0,
        None,
        None,
        None,
    )
    .unwrap()
}

pub fn chunk(kind: ScreenStreamChunkKind, epoch: u64, at: u64, payload: Bytes, size: (i64, i64)) -> ScreenStreamEvent {
    static SEQUENCE: AtomicUsize = AtomicUsize::new(1);
    ScreenStreamEvent::Chunk(
        EncodedScreenChunk::new(
            kind,
            ScreenStreamCodec::H264,
            ScreenStreamFormat::Avcc,
            ScreenStreamEpoch::new(epoch).unwrap(),
            SEQUENCE.fetch_add(1, Ordering::Relaxed) as u64,
            at,
            geometry(size.0, size.1),
            payload,
        )
        .unwrap(),
    )
}

enum Item {
    Event(ScreenStreamEvent),
    End,
    Fail(ScreenStreamTerminal),
}

#[derive(Default)]
struct State {
    queue: VecDeque<Item>,
    waiting: bool,
    cancelled: bool,
    cancel_count: usize,
}

/// Delivers what was pushed, in order, then stays open, ends (`finish`) or fails (`fail`).
#[derive(Default)]
pub struct FakeSubscription {
    state: Mutex<State>,
    changed: Notify,
    parked: Notify,
}

impl FakeSubscription {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn enqueue(&self, item: Item) {
        {
            let mut state = self.lock();
            state.queue.push_back(item);
            state.waiting = false;
        }
        self.changed.notify_one();
    }

    pub fn push(&self, event: ScreenStreamEvent) {
        self.enqueue(Item::Event(event));
    }

    pub fn finish(&self) {
        self.enqueue(Item::End);
    }

    pub fn fail(&self, terminal: ScreenStreamTerminal) {
        self.enqueue(Item::Fail(terminal));
    }

    /// A whole stream, its configuration first, at 30 fps from `start`.
    pub fn push_stream(&self, frames: u64, epoch: u64, start: u64) {
        let size = (160, 96);
        self.push(chunk(ScreenStreamChunkKind::Configuration, epoch, start, avcc(160, 96), size));
        for index in 0..frames {
            let kind = if index == 0 { ScreenStreamChunkKind::Keyframe } else { ScreenStreamChunkKind::Delta };
            self.push(chunk(kind, epoch, start + index * 33_000_000, unit(index), size));
        }
    }

    pub fn cancel_count(&self) -> usize {
        self.lock().cancel_count
    }

    /// Returns once every pushed event was taken and the reader waits for the next.
    pub async fn wait_until_idle(&self) {
        loop {
            let parked = self.parked.notified();
            {
                let state = self.lock();
                if state.queue.is_empty() && state.waiting {
                    return;
                }
            }
            parked.await;
        }
    }
}

#[async_trait]
impl PlatformScreenStreamSubscription for FakeSubscription {
    async fn next(&self) -> Result<Option<ScreenStreamEvent>, ScreenStreamTerminal> {
        loop {
            let changed = self.changed.notified();
            {
                let mut state = self.lock();
                if state.cancelled {
                    return Ok(None);
                }
                match state.queue.pop_front() {
                    Some(Item::Event(event)) => return Ok(Some(event)),
                    Some(Item::End) => return Ok(None),
                    Some(Item::Fail(terminal)) => return Err(terminal),
                    None => state.waiting = true,
                }
            }
            self.parked.notify_waiters();
            changed.await;
        }
    }

    fn request_keyframe(&self) {}

    fn cancel(&self) {
        {
            let mut state = self.lock();
            state.cancel_count += 1;
            state.cancelled = true;
        }
        self.changed.notify_one();
    }
}

/// The body of the first box at `path`, looking inside each box named on the way.
pub fn find<'a>(mut bytes: &'a [u8], path: &[&str]) -> Option<&'a [u8]> {
    let (name, rest) = path.split_first()?;
    while bytes.len() >= 8 {
        let mut size = u64::from(u32::from_be_bytes(bytes[..4].try_into().ok()?));
        let mut header = 8;
        if size == 1 {
            size = u64::from_be_bytes(bytes.get(8..16)?.try_into().ok()?);
            header = 16;
        }
        let body = bytes.get(header..size as usize)?;
        if &bytes[4..8] == name.as_bytes() {
            return if rest.is_empty() { Some(body) } else { find(body, rest) };
        }
        bytes = &bytes[size as usize..];
    }
    None
}

pub fn number(bytes: &[u8], offset: usize) -> u32 {
    u32::from_be_bytes(bytes[offset..offset + 4].try_into().unwrap())
}

const TABLE: [&str; 5] = ["moov", "trak", "mdia", "minf", "stbl"];

fn table<'a>(file: &'a [u8], name: &'a str) -> Option<&'a [u8]> {
    let mut path = TABLE.to_vec();
    path.push(name);
    find(file, &path)
}

/// How many samples a finished file's table lists.
pub fn sample_count(file: &[u8]) -> u32 {
    number(table(file, "stsz").unwrap(), 8)
}

/// The movie's length in seconds.
pub fn duration_seconds(file: &[u8]) -> f64 {
    let header = find(file, &["moov", "mvhd"]).unwrap();
    let ticks = u64::from_be_bytes(header[24..32].try_into().unwrap());
    ticks as f64 / f64::from(number(header, 20))
}
