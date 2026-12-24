//! The encoded pictures of a finished video file, read back in order.

use std::fs::File;
use std::io::{self, BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use trail_stream::ScreenStreamCodec;

use crate::sound_file::{Movie, child, invalid, open, scale, u32_at, u64_at};

const TABLE: [&[u8; 4]; 3] = [b"mdia", b"minf", b"stbl"];

/// One encoded picture, in the order they are decoded.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RecordedPicture {
    offset: u64,
    size: u32,
    /// When it shows on the movie's clock. A picture may be decoded before one that shows earlier.
    pub at_nanoseconds: u64,
}

pub struct RecordedVideoFile {
    file: BufReader<File>,
    pub codec: ScreenStreamCodec,
    /// The decoder configuration record (`avcC` or `hvcC`).
    pub configuration: Vec<u8>,
    /// The size a player shows it at, before it is turned upright.
    pub size: (u32, u32),
    /// How a player turns it upright: `x' = a x + c y`, `y' = b x + d y`, as `[a, b, c, d]`.
    pub orientation: [f64; 4],
    /// When the last picture leaves the screen, on the movie's clock.
    pub end_nanoseconds: u64,
    pub pictures: Vec<RecordedPicture>,
}

impl RecordedVideoFile {
    /// Reads the index of the file's video track.
    pub fn open(path: &Path) -> io::Result<Self> {
        let (mut file, length) = open(path)?;
        let movie = Movie::read(&mut file, length)?;
        for track in movie.tracks() {
            let track = track?;
            let handler = child(track, &[b"mdia", b"hdlr"])?.ok_or_else(|| invalid("a track has no handler"))?;
            if track[handler].get(8..12) == Some(b"vide") {
                return Self::read(file, track, movie.timescale);
            }
        }
        Err(invalid("the file has no pictures"))
    }

    fn read(file: BufReader<File>, track: &[u8], movie_timescale: u32) -> io::Result<Self> {
        let table = |kind: &[u8; 4]| -> io::Result<Option<&[u8]>> {
            Ok(child(track, &[TABLE[0], TABLE[1], TABLE[2], kind])?.map(|range| &track[range]))
        };
        let needed = |kind: &[u8; 4]| table(kind)?.ok_or_else(|| invalid("the pictures have no index"));
        let (codec, configuration) = description(needed(b"stsd")?)?;

        let header = child(track, &[b"tkhd"])?.ok_or_else(|| invalid("a track has no header"))?;
        let header = &track[header];
        let last = header.len().checked_sub(8).ok_or_else(|| invalid("a track's header ends early"))?;
        let size = (u32_at(header, last)? >> 16, u32_at(header, last + 4)? >> 16);
        // The matrix lies right before the size: rows of three, the last of each not used here.
        let matrix = last.checked_sub(36).ok_or_else(|| invalid("a track's header ends early"))?;
        let mut orientation = [0.0; 4];
        for (value, place) in orientation.iter_mut().zip([0, 4, 12, 16]) {
            *value = f64::from(u32_at(header, matrix + place)? as i32) / 65_536.0;
        }

        let media = child(track, &[b"mdia", b"mdhd"])?.ok_or_else(|| invalid("a track has no media header"))?;
        let media = &track[media];
        let timescale = u32_at(media, if media.first() == Some(&1) { 20 } else { 12 })?;
        let edit = first_edit(track)?;
        let start = scale(edit.wait, movie_timescale, 1_000_000_000);
        let (mut times, last) = times(needed(b"stts")?)?;
        if let Some(offsets) = table(b"ctts")? {
            delay(&mut times, offsets)?;
        }
        let shown = |ticks: u64| start + scale(ticks.saturating_sub(edit.skipped), timescale, 1_000_000_000);
        let whole = shown(times.iter().max().map_or(0, |latest| latest.saturating_add(last)));
        let end_nanoseconds = match edit.length {
            Some(length) => whole.min(start + scale(length, movie_timescale, 1_000_000_000)),
            None => whole,
        };
        let places = places(needed(b"stsc")?, needed(b"stsz")?, table(b"co64")?, table(b"stco")?)?;
        if times.len() != places.len() {
            return Err(invalid("the pictures' index does not add up"));
        }
        let pictures = times
            .into_iter()
            .zip(places)
            .map(|(ticks, (offset, size))| RecordedPicture { offset, size, at_nanoseconds: shown(ticks) })
            .collect();
        Ok(Self { file, codec, configuration, size, orientation, end_nanoseconds, pictures })
    }

    /// The picture's access unit, each NAL unit behind its length.
    pub fn payload(&mut self, picture: &RecordedPicture) -> io::Result<Vec<u8>> {
        self.file.seek(SeekFrom::Start(picture.offset))?;
        let mut payload = Vec::new();
        (&mut self.file).take(u64::from(picture.size)).read_to_end(&mut payload)?;
        if payload.len() != picture.size as usize {
            return Err(io::ErrorKind::UnexpectedEof.into());
        }
        Ok(payload)
    }
}

fn description(descriptions: &[u8]) -> io::Result<(ScreenStreamCodec, Vec<u8>)> {
    /// The fields of a picture's sample entry, before its boxes.
    const FIELDS: usize = 78;
    let entries = descriptions.get(8..).unwrap_or_default();
    for (codec, entry, record) in [
        (ScreenStreamCodec::H264, b"avc1", b"avcC"),
        (ScreenStreamCodec::H264, b"avc3", b"avcC"),
        (ScreenStreamCodec::Hevc, b"hvc1", b"hvcC"),
        (ScreenStreamCodec::Hevc, b"hev1", b"hvcC"),
    ] {
        let Some(range) = child(entries, &[entry])? else { continue };
        let boxes = entries[range].get(FIELDS..).ok_or_else(|| invalid("a picture's description ends early"))?;
        let record = child(boxes, &[record])?.ok_or_else(|| invalid("the pictures cannot be decoded"))?;
        return Ok((codec, boxes[record].to_vec()));
    }
    Err(invalid("the pictures have an unknown encoding"))
}

/// The part of the track that plays.
#[derive(Default)]
struct Edit {
    /// How long the movie waits before the track, in the movie's ticks.
    wait: u64,
    /// How many of the track's own ticks are skipped.
    skipped: u64,
    /// How long it plays, in the movie's ticks; `None` for all of it.
    length: Option<u64>,
}

fn first_edit(track: &[u8]) -> io::Result<Edit> {
    let Some(range) = child(track, &[b"edts", b"elst"])? else { return Ok(Edit::default()) };
    let list = &track[range];
    let long = list.first() == Some(&1);
    let mut wait = 0;
    for index in 0..u32_at(list, 4)? as usize {
        let (length, media) = if long {
            (u64_at(list, 8 + index * 20)?, u64_at(list, 16 + index * 20)?)
        } else {
            let media = u32_at(list, 12 + index * 12)? as i32;
            (u64::from(u32_at(list, 8 + index * 12)?), i64::from(media) as u64)
        };
        if media != u64::MAX {
            return Ok(Edit { wait, skipped: media, length: (length > 0).then_some(length) });
        }
        wait += length;
    }
    Ok(Edit { wait, ..Edit::default() })
}

/// When each sample starts, and how long the last one takes, in the track's ticks.
fn times(table: &[u8]) -> io::Result<(Vec<u64>, u64)> {
    let mut times = Vec::new();
    let (mut now, mut last) = (0u64, 0u64);
    for run in 0..u32_at(table, 4)? as usize {
        let (count, length) = (u32_at(table, 8 + run * 8)?, u32_at(table, 12 + run * 8)?);
        for _ in 0..count {
            times.push(now);
            last = u64::from(length);
            now += last;
        }
    }
    Ok((times, last))
}

/// Moves each sample from when it is decoded to when it shows.
fn delay(times: &mut [u64], table: &[u8]) -> io::Result<()> {
    let mut times = times.iter_mut();
    for run in 0..u32_at(table, 4)? as usize {
        // Some writers give a negative delay in either version of the table.
        let (count, delay) = (u32_at(table, 8 + run * 8)?, u32_at(table, 12 + run * 8)? as i32);
        for time in times.by_ref().take(count as usize) {
            *time = time.saturating_add_signed(i64::from(delay));
        }
    }
    Ok(())
}

/// Where each sample lies in the file, and its size.
fn places(chunks: &[u8], sizes: &[u8], long: Option<&[u8]>, short: Option<&[u8]>) -> io::Result<Vec<(u64, u32)>> {
    let (same, count) = (u32_at(sizes, 4)?, u32_at(sizes, 8)? as usize);
    let size = |sample: usize| if same > 0 { Ok(same) } else { u32_at(sizes, 12 + sample * 4) };
    let offsets = long.or(short).ok_or_else(|| invalid("a track has no chunks"))?;
    let runs = u32_at(chunks, 4)? as usize;
    let mut places = Vec::new();
    let mut run = 0;
    for chunk in 0..u32_at(offsets, 4)? as usize {
        // A run holds from its first chunk, counted from one, to the next run's.
        while run + 1 < runs && u32_at(chunks, 8 + (run + 1) * 12)? as usize <= chunk + 1 {
            run += 1;
        }
        let mut at =
            if long.is_some() { u64_at(offsets, 8 + chunk * 8)? } else { u64::from(u32_at(offsets, 8 + chunk * 4)?) };
        for _ in 0..u32_at(chunks, 12 + run * 12)? {
            if places.len() == count {
                break;
            }
            let size = size(places.len())?;
            places.push((at, size));
            at += u64::from(size);
        }
    }
    Ok(places)
}
