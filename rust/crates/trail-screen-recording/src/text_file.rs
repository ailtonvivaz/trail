//! A file with one subtitle track (3GPP timed text, `tx3g`), to join with a video. It is not
//! enabled: a player offers it and never forces it on the picture.

use std::io::{self, Write};
use std::path::Path;

use crate::mp4::{Body, boxed, file_type, full, large_data_header};

const TIMESCALE: u32 = 1_000;
/// Part of the movie, shown in previews, not enabled.
const FLAGS: u32 = 6;

/// A text on screen, or nothing while `text` is empty.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TimedText {
    pub text: String,
    pub milliseconds: u32,
}

/// Writes `texts`, one after the other from zero, to `file`. `size` is the video's.
pub fn write_texts(texts: &[TimedText], size: (u16, u16), file: &Path) -> io::Result<()> {
    let mut data = Vec::new();
    let mut lengths = Vec::with_capacity(texts.len());
    for text in texts {
        let bytes = text.text.as_bytes();
        // The length before a text has 16 bits.
        let end = (0..=bytes.len().min(usize::from(u16::MAX))).rev().find(|&end| text.text.is_char_boundary(end));
        let bytes = &bytes[..end.unwrap_or(0)];
        data.extend((bytes.len() as u16).to_be_bytes());
        data.extend(bytes);
        lengths.push(bytes.len() as u32 + 2);
    }
    let kind = file_type();
    let header = large_data_header(data.len() as u64);
    let start = (kind.len() + header.len()) as u64;
    let mut output = io::BufWriter::new(std::fs::File::create(file)?);
    for part in [&kind, &header, &data, &movie(texts, &lengths, size, start)] {
        output.write_all(part)?;
    }
    output.flush()
}

fn movie(texts: &[TimedText], lengths: &[u32], (width, height): (u16, u16), start: u64) -> Vec<u8> {
    let duration: u64 = texts.iter().map(|text| u64::from(text.milliseconds)).sum();
    let count = texts.len() as u32;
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
        .u32(u32::from(width) << 16)
        .u32(u32::from(height) << 16);
    let media_header = Body::default().u64(0).u64(0).u32(TIMESCALE).u64(duration).u16(0x55c4).u16(0); // "und"
    let handler = Body::default().u32(0).bytes(b"sbtl").zeros(12).bytes(b"SubtitleHandler\0");

    // White on nothing, centered at the bottom of the picture.
    let font = Body::default().u16(1).u16(1).bytes(&[5]).bytes(b"Serif");
    let entry = Body::default()
        .zeros(6)
        .u16(1) // data_reference_index
        .u32(0) // display flags
        .bytes(&[1, 0xff]) // justified: center, bottom
        .zeros(4) // background color
        .u16(0)
        .u16(0)
        .u16(height)
        .u16(width)
        .u16(0) // the style's first and last character: all
        .u16(0)
        .u16(1) // font
        .bytes(&[0, (height / 20).clamp(12, 200) as u8])
        .bytes(&[0xff; 4])
        .bytes(&boxed(b"ftab", &font.0));
    let mut table = full(b"stsd", 0, 0, &Body::default().u32(1).bytes(&boxed(b"tx3g", &entry.0)).0);
    let times = texts.iter().fold(Body::default().u32(count), |body, text| body.u32(1).u32(text.milliseconds));
    table.extend(full(b"stts", 0, 0, &times.0));
    table.extend(full(b"stsc", 0, 0, &Body::default().u32(1).u32(1).u32(count).u32(1).0));
    let sizes = lengths.iter().fold(Body::default().u32(0).u32(count), |body, &length| body.u32(length));
    table.extend(full(b"stsz", 0, 0, &sizes.0));
    table.extend(full(b"co64", 0, 0, &Body::default().u32(1).u64(start).0));

    let data_reference = Body::default().u32(1).bytes(&full(b"url ", 0, 1, &[]));
    let mut information = full(b"nmhd", 0, 0, &[]);
    information.extend(boxed(b"dinf", &full(b"dref", 0, 0, &data_reference.0)));
    information.extend(boxed(b"stbl", &table));
    let mut media = full(b"mdhd", 1, 0, &media_header.0);
    media.extend(full(b"hdlr", 0, 0, &handler.0));
    media.extend(boxed(b"minf", &information));
    let mut track = full(b"tkhd", 1, FLAGS, &track_header.0);
    track.extend(boxed(b"mdia", &media));
    let mut movie = full(b"mvhd", 1, 0, &header.0);
    movie.extend(boxed(b"trak", &track));
    boxed(b"moov", &movie)
}
