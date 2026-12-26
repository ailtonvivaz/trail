//! The MP4 (ISO/IEC 14496-12) boxes of a one-track video file: the fragmented form written while
//! recording, readable even if nothing ever closes it, and the sample-table form of a finished file.

use trail_runtime::ScreenPixelSize;
use trail_stream::ScreenStreamCodec;

/// Ticks per second of the movie and of the media.
pub(crate) const TIMESCALE: u32 = 90_000;

const SYNC_SAMPLE_FLAGS: u32 = 0x0200_0000;
const DEPENDENT_SAMPLE_FLAGS: u32 = 0x0101_0000;
const IDENTITY_MATRIX: [u32; 9] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000];

/// One access unit in a file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Sample {
    pub offset: u64,
    pub size: u32,
    pub duration: u32,
    pub is_sync: bool,
}

pub(crate) struct Track<'a> {
    pub codec: ScreenStreamCodec,
    pub configuration: &'a [u8],
    pub coded_size: ScreenPixelSize,
    pub visible_size: ScreenPixelSize,
    /// Where the first sample shows on the movie's clock; the time before it is an empty edit.
    pub start_ticks: u64,
}

pub(crate) fn boxed(kind: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let mut result = Vec::with_capacity(body.len() + 8);
    result.extend_from_slice(&((body.len() + 8) as u32).to_be_bytes());
    result.extend_from_slice(kind);
    result.extend_from_slice(body);
    result
}

pub(crate) fn full(kind: &[u8; 4], version: u8, flags: u32, body: &[u8]) -> Vec<u8> {
    let mut content = ((u32::from(version) << 24) | flags).to_be_bytes().to_vec();
    content.extend_from_slice(body);
    boxed(kind, &content)
}

#[derive(Default)]
pub(crate) struct Body(pub Vec<u8>);

impl Body {
    pub fn u16(mut self, value: u16) -> Self {
        self.0.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn u32(mut self, value: u32) -> Self {
        self.0.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn u64(mut self, value: u64) -> Self {
        self.0.extend_from_slice(&value.to_be_bytes());
        self
    }

    pub fn zeros(mut self, count: usize) -> Self {
        self.0.resize(self.0.len() + count, 0);
        self
    }

    pub fn bytes(mut self, value: &[u8]) -> Self {
        self.0.extend_from_slice(value);
        self
    }

    pub fn matrix(self) -> Self {
        IDENTITY_MATRIX.into_iter().fold(self, Self::u32)
    }
}

pub(crate) fn file_type() -> Vec<u8> {
    boxed(b"ftyp", &Body::default().bytes(b"isom").u32(0x200).bytes(b"isomiso6mp41").0)
}

fn sample_entry(track: &Track) -> Vec<u8> {
    let (entry, configuration): (&[u8; 4], &[u8; 4]) = match track.codec {
        ScreenStreamCodec::H264 => (b"avc1", b"avcC"),
        ScreenStreamCodec::Hevc => (b"hvc1", b"hvcC"),
    };
    let (coded, visible) = (track.coded_size, track.visible_size);
    let mut body = Body::default()
        .zeros(6)
        .u16(1) // data_reference_index
        .zeros(16)
        .u16(coded.width as u16)
        .u16(coded.height as u16)
        .u32(0x0048_0000) // 72 dpi
        .u32(0x0048_0000)
        .zeros(4)
        .u16(1) // frame_count
        .zeros(32) // compressorname
        .u16(0x0018) // depth
        .u16(0xffff)
        .bytes(&boxed(configuration, track.configuration));
    if visible != coded {
        // Offsets run from the coded picture's center to the aperture's: the visible part sits at
        // the top left, so they are negative.
        let aperture = Body::default()
            .u32(visible.width as u32)
            .u32(1)
            .u32(visible.height as u32)
            .u32(1)
            .u32((visible.width - coded.width) as i32 as u32)
            .u32(2)
            .u32((visible.height - coded.height) as i32 as u32)
            .u32(2);
        body = body.bytes(&boxed(b"clap", &aperture.0));
    }
    boxed(entry, &body.0)
}

fn sample_table(track: &Track, samples: &[Sample]) -> Vec<u8> {
    let count = samples.len() as u32;
    let descriptions = full(b"stsd", 0, 0, &Body::default().u32(1).bytes(&sample_entry(track)).0);

    let mut runs: Vec<(u32, u32)> = Vec::new();
    for sample in samples {
        match runs.last_mut() {
            Some((length, duration)) if *duration == sample.duration => *length += 1,
            _ => runs.push((1, sample.duration)),
        }
    }
    let times = runs
        .iter()
        .fold(Body::default().u32(runs.len() as u32), |body, &(length, duration)| body.u32(length).u32(duration));

    let mut table = descriptions;
    table.extend(full(b"stts", 0, 0, &times.0));
    if samples.iter().any(|sample| !sample.is_sync) {
        let syncs: Vec<u32> = (1..).zip(samples).filter(|(_, s)| s.is_sync).map(|(number, _)| number).collect();
        let body = syncs.iter().fold(Body::default().u32(syncs.len() as u32), |body, &n| body.u32(n));
        table.extend(full(b"stss", 0, 0, &body.0));
    }
    // Every sample lies in one chunk, back to back.
    let chunks = match samples.first() {
        Some(_) => Body::default().u32(1).u32(1).u32(count).u32(1),
        None => Body::default().u32(0),
    };
    table.extend(full(b"stsc", 0, 0, &chunks.0));
    let sizes = samples.iter().fold(Body::default().u32(0).u32(count), |body, sample| body.u32(sample.size));
    table.extend(full(b"stsz", 0, 0, &sizes.0));
    let offsets = match samples.first() {
        Some(first) => Body::default().u32(1).u64(first.offset),
        None => Body::default().u32(0),
    };
    table.extend(full(b"co64", 0, 0, &offsets.0));
    boxed(b"stbl", &table)
}

/// The `moov` of a finished file; with `fragmented`, of one whose samples follow in fragments.
pub(crate) fn movie(track: &Track, samples: &[Sample], fragmented: bool) -> Vec<u8> {
    let media_duration: u64 = samples.iter().map(|sample| u64::from(sample.duration)).sum();
    // A fragmented file's length is not known yet.
    let duration = if fragmented { 0 } else { track.start_ticks + media_duration };

    let header = Body::default()
        .u64(0)
        .u64(0)
        .u32(TIMESCALE)
        .u64(duration)
        .u32(0x0001_0000) // rate
        .u16(0x0100) // volume
        .zeros(10)
        .matrix()
        .zeros(24)
        .u32(2); // next_track_ID
    let track_header = Body::default()
        .u64(0)
        .u64(0)
        .u32(1) // track_ID
        .zeros(4)
        .u64(duration)
        .zeros(16)
        .matrix()
        .u32((track.visible_size.width as u32) << 16)
        .u32((track.visible_size.height as u32) << 16);

    let mut trak = full(b"tkhd", 1, 7, &track_header.0);
    if track.start_ticks > 0 {
        let edits = Body::default()
            .u32(2)
            .u64(track.start_ticks)
            .u64(u64::MAX) // media_time -1: an empty edit
            .u32(0x0001_0000)
            .u64(if fragmented { 0 } else { media_duration })
            .u64(0)
            .u32(0x0001_0000);
        trak.extend(boxed(b"edts", &full(b"elst", 1, 0, &edits.0)));
    }

    let media_header = Body::default()
        .u64(0)
        .u64(0)
        .u32(TIMESCALE)
        .u64(if fragmented { 0 } else { media_duration })
        .u16(0x55c4) // "und"
        .u16(0);
    let handler = Body::default().u32(0).bytes(b"vide").zeros(12).bytes(b"VideoHandler\0");
    let data_reference = Body::default().u32(1).bytes(&full(b"url ", 0, 1, &[]));
    let mut information = full(b"vmhd", 0, 1, &[0; 8]);
    information.extend(boxed(b"dinf", &full(b"dref", 0, 0, &data_reference.0)));
    information.extend(sample_table(track, if fragmented { &[] } else { samples }));

    let mut media = full(b"mdhd", 1, 0, &media_header.0);
    media.extend(full(b"hdlr", 0, 0, &handler.0));
    media.extend(boxed(b"minf", &information));
    trak.extend(boxed(b"mdia", &media));

    let mut movie = full(b"mvhd", 1, 0, &header.0);
    movie.extend(boxed(b"trak", &trak));
    if fragmented {
        let defaults = Body::default().u32(1).u32(1).u32(0).u32(0).u32(0);
        movie.extend(boxed(b"mvex", &full(b"trex", 0, 0, &defaults.0)));
    }
    boxed(b"moov", &movie)
}

/// The `moof` of a fragment holding one sample, whose bytes follow in the next `mdat`.
pub(crate) fn fragment(sequence: u32, decode_time: u64, sample: &Sample) -> Vec<u8> {
    let build = |data_offset: u32| {
        let run = Body::default()
            .u32(1)
            .u32(data_offset)
            .u32(sample.duration)
            .u32(sample.size)
            .u32(if sample.is_sync { SYNC_SAMPLE_FLAGS } else { DEPENDENT_SAMPLE_FLAGS });
        let mut traf = full(b"tfhd", 0, 0x02_0000, &Body::default().u32(1).0);
        traf.extend(full(b"tfdt", 1, 0, &Body::default().u64(decode_time).0));
        traf.extend(full(b"trun", 0, 0x00_0701, &run.0));
        let mut moof = full(b"mfhd", 0, 0, &Body::default().u32(sequence).0);
        moof.extend(boxed(b"traf", &traf));
        boxed(b"moof", &moof)
    };
    // The data starts after this box and the `mdat` header; the box's length does not depend on it.
    let length = build(0).len() as u32;
    build(length + 8)
}

/// The header of an `mdat` holding `length` bytes, with a 64-bit size.
pub(crate) fn large_data_header(length: u64) -> Vec<u8> {
    Body::default().u32(1).bytes(b"mdat").u64(length + 16).0
}

/// The header of a fragment's `mdat`.
pub(crate) fn data_header(length: u32) -> Vec<u8> {
    Body::default().u32(length + 8).bytes(b"mdat").0
}
