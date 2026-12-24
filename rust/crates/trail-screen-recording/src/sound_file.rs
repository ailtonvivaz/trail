//! The MP4 (`.m4a`) file of an AAC track, and a video file joined with its sound file. Nothing is
//! encoded or decoded here.

use std::fs::File;
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

use crate::mp4::{Body, TIMESCALE, boxed, full, large_data_header};

/// The longest `moov` read: hours of video stay far below it.
const MAXIMUM_MOVIE: u64 = 256 << 20;

/// An AAC sound file being written, packet by packet.
pub struct AacFile<W> {
    file: W,
    sample_rate: u32,
    channels: u32,
    packet_frames: u32,
    sizes: Vec<u32>,
    data_start: u64,
    data_length: u64,
}

impl<W: Write + Seek> AacFile<W> {
    /// Each packet holds `packet_frames`: 1024 in AAC-LC, 480 in the AAC-ELD an iPhone sends.
    pub fn start(mut file: W, sample_rate: u32, channels: u32, packet_frames: u32) -> io::Result<Self> {
        let kind = boxed(b"ftyp", &Body::default().bytes(b"M4A ").u32(0).bytes(b"M4A mp42isom").0);
        file.write_all(&kind)?;
        let header = large_data_header(0);
        file.write_all(&header)?;
        let data_start = (kind.len() + header.len()) as u64;
        Ok(Self { file, sample_rate, channels, packet_frames, sizes: Vec::new(), data_start, data_length: 0 })
    }

    pub fn append(&mut self, packet: &[u8]) -> io::Result<()> {
        self.file.write_all(packet)?;
        self.sizes.push(packet.len() as u32);
        self.data_length += packet.len() as u64;
        Ok(())
    }

    /// The frames of the packets written so far.
    pub fn frames(&self) -> u64 {
        self.sizes.len() as u64 * u64::from(self.packet_frames)
    }

    /// Closes a file of `frames` that play after the first `priming`, which the encoder added.
    /// `configuration` is the stream's AudioSpecificConfig.
    pub fn finish(mut self, configuration: &[u8], priming: u32, frames: u64) -> io::Result<()> {
        self.file.write_all(&self.movie(configuration, priming, frames))?;
        let header = large_data_header(self.data_length);
        self.file.seek(SeekFrom::Start(self.data_start - header.len() as u64))?;
        self.file.write_all(&header)?;
        self.file.flush()
    }

    fn movie(&self, configuration: &[u8], priming: u32, frames: u64) -> Vec<u8> {
        let rate = u64::from(self.sample_rate);
        let duration = (frames * u64::from(TIMESCALE)).div_ceil(rate);
        let packets = self.sizes.len() as u32;

        let mut track = full(b"tkhd", 1, 7, &track_header(1, duration, 0x0100).0);
        let edit = Body::default().u32(1).u64(duration).u64(u64::from(priming)).u32(0x0001_0000);
        track.extend(boxed(b"edts", &full(b"elst", 1, 0, &edit.0)));
        let media_header = Body::default()
            .u64(0)
            .u64(0)
            .u32(self.sample_rate)
            .u64(self.frames())
            .u16(0x55c4) // "und"
            .u16(0);
        let handler = Body::default().u32(0).bytes(b"soun").zeros(12).bytes(b"SoundHandler\0");
        let data_reference = Body::default().u32(1).bytes(&full(b"url ", 0, 1, &[]));

        let entry = Body::default()
            .zeros(6)
            .u16(1) // data_reference_index
            .zeros(8)
            .u16(self.channels as u16)
            .u16(16) // bits a sample
            .zeros(4)
            .u32(self.sample_rate << 16)
            .bytes(&full(b"esds", 0, 0, &descriptor(configuration)));
        let mut table = full(b"stsd", 0, 0, &Body::default().u32(1).bytes(&boxed(b"mp4a", &entry.0)).0);
        table.extend(full(b"stts", 0, 0, &Body::default().u32(1).u32(packets).u32(self.packet_frames).0));
        // Every packet lies in one chunk, back to back.
        table.extend(full(b"stsc", 0, 0, &Body::default().u32(1).u32(1).u32(packets).u32(1).0));
        let sizes = self.sizes.iter().fold(Body::default().u32(0).u32(packets), |body, &size| body.u32(size));
        table.extend(full(b"stsz", 0, 0, &sizes.0));
        table.extend(full(b"co64", 0, 0, &Body::default().u32(1).u64(self.data_start).0));

        let mut information = full(b"smhd", 0, 0, &[0; 4]);
        information.extend(boxed(b"dinf", &full(b"dref", 0, 0, &data_reference.0)));
        information.extend(boxed(b"stbl", &table));
        let mut media = full(b"mdhd", 1, 0, &media_header.0);
        media.extend(full(b"hdlr", 0, 0, &handler.0));
        media.extend(boxed(b"minf", &information));
        track.extend(boxed(b"mdia", &media));

        let mut movie = full(b"mvhd", 1, 0, &movie_header(TIMESCALE, duration, 2).0);
        movie.extend(boxed(b"trak", &track));
        boxed(b"moov", &movie)
    }
}

fn movie_header(timescale: u32, duration: u64, next_track: u32) -> Body {
    Body::default()
        .u64(0)
        .u64(0)
        .u32(timescale)
        .u64(duration)
        .u32(0x0001_0000) // rate
        .u16(0x0100) // volume
        .zeros(10)
        .matrix()
        .zeros(24)
        .u32(next_track)
}

fn track_header(track: u32, duration: u64, volume: u16) -> Body {
    Body::default().u64(0).u64(0).u32(track).zeros(4).u64(duration).zeros(12).u16(volume).zeros(2).matrix().zeros(8)
}

/// The ES_Descriptor of an AAC stream. Every length here is below 128, so each fits one byte.
fn descriptor(configuration: &[u8]) -> Vec<u8> {
    let mut decoder = vec![0x40, 0x15, 0, 0, 0]; // AAC, audio stream, buffer size 0
    decoder.extend([0; 8]); // max and average bit rate unknown
    decoder.extend([0x05, configuration.len() as u8]);
    decoder.extend(configuration);
    let mut stream = vec![0, 0, 0, 0x04, decoder.len() as u8];
    stream.extend(decoder);
    stream.extend([0x06, 0x01, 0x02]);
    let mut result = vec![0x03, stream.len() as u8];
    result.extend(stream);
    result
}

/// Writes `video` with `sound` beside its pictures into `file`: both tracks as they are. The sound
/// starts `sound_start_nanoseconds` into the video. Returns the file's length.
pub fn join_sound(video: &Path, sound: &Path, sound_start_nanoseconds: u64, file: &Path) -> io::Result<u64> {
    join_tracks(video, &[Companion { file: sound, start_nanoseconds: sound_start_nanoseconds }], file)
}

/// A file with one track that plays along a video.
#[derive(Debug, Clone, Copy)]
pub struct Companion<'a> {
    pub file: &'a Path,
    /// Where it starts on the video's clock.
    pub start_nanoseconds: u64,
}

/// Writes `video` with every companion's track beside its pictures into `file`, each as it is.
/// Returns the file's length.
pub fn join_tracks(video: &Path, companions: &[Companion<'_>], file: &Path) -> io::Result<u64> {
    let (mut pictures, video_length) = open(video)?;
    let video_movie = Movie::read(&mut pictures, video_length)?;

    let mut output = BufWriter::new(File::create(file)?);
    let kind = crate::mp4::file_type();
    output.write_all(&kind)?;
    let mut length = kind.len() as u64;
    // Each file goes whole into the data, so its samples keep their places in it.
    let mut add = |source: &mut BufReader<File>, source_length: u64| -> io::Result<u64> {
        let header = large_data_header(source_length);
        output.write_all(&header)?;
        let start = length + header.len() as u64;
        source.seek(SeekFrom::Start(0))?;
        length = start + io::copy(&mut source.take(source_length), &mut output)?;
        Ok(start)
    };

    let start = add(&mut pictures, video_length)?;
    let mut tracks = Vec::new();
    for track in video_movie.tracks() {
        let mut track = track?.to_vec();
        shift(&mut track, start)?;
        tracks.extend(boxed(b"trak", &track));
    }
    let (mut end, mut number) = (video_movie.duration, video_movie.next_track);
    for companion in companions {
        let (mut samples, companion_length) = open(companion.file)?;
        let movie = Movie::read(&mut samples, companion_length)?;
        let data = add(&mut samples, companion_length)?;
        let track = movie.tracks().next().ok_or_else(|| invalid("a joined file has no track"))??;
        let start = scale(companion.start_nanoseconds, 1_000_000_000, video_movie.timescale);
        end = end.max(start + scale(movie.duration, movie.timescale, video_movie.timescale));
        let mut track = track.to_vec();
        shift(&mut track, data)?;
        let track = placed(&track, number, start, |ticks| scale(ticks, movie.timescale, video_movie.timescale))?;
        tracks.extend(boxed(b"trak", &track));
        number += 1;
    }

    let mut movie = full(b"mvhd", 1, 0, &movie_header(video_movie.timescale, end, number).0);
    movie.extend(tracks);
    let movie = boxed(b"moov", &movie);
    output.write_all(&movie)?;
    output.flush()?;
    Ok(length + movie.len() as u64)
}

pub(crate) fn open(path: &Path) -> io::Result<(BufReader<File>, u64)> {
    let file = File::open(path)?;
    let length = file.metadata()?.len();
    Ok((BufReader::new(file), length))
}

pub(crate) fn invalid(message: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

pub(crate) fn scale(value: u64, from: u32, to: u32) -> u64 {
    u64::try_from(u128::from(value) * u128::from(to) / u128::from(from.max(1))).unwrap_or(u64::MAX)
}

pub(crate) fn u32_at(bytes: &[u8], at: usize) -> io::Result<u32> {
    let field = bytes.get(at..at + 4).and_then(|field| field.try_into().ok());
    field.map(u32::from_be_bytes).ok_or_else(|| invalid("a box ends early"))
}

pub(crate) fn u64_at(bytes: &[u8], at: usize) -> io::Result<u64> {
    Ok(u64::from(u32_at(bytes, at)?) << 32 | u64::from(u32_at(bytes, at + 4)?))
}

/// The kind and the content's range of each box in `bytes`.
fn boxes(bytes: &[u8]) -> impl Iterator<Item = io::Result<([u8; 4], std::ops::Range<usize>)>> + '_ {
    let mut at = 0;
    std::iter::from_fn(move || {
        if at >= bytes.len() {
            return None;
        }
        let read = || -> io::Result<_> {
            let size = u32_at(bytes, at)?;
            let kind = u32_at(bytes, at + 4)?.to_be_bytes();
            let (header, size) = match size {
                0 => (8, (bytes.len() - at) as u64),
                1 => (16, u64_at(bytes, at + 8)?),
                size => (8, u64::from(size)),
            };
            let end = usize::try_from(size).ok().and_then(|size| at.checked_add(size));
            let end = end.filter(|&end| end <= bytes.len() && end >= at + header);
            Ok((kind, at + header..end.ok_or_else(|| invalid("a box is longer than its place"))?))
        };
        let result = read();
        at = result.as_ref().map_or(bytes.len(), |(_, content)| content.end);
        Some(result)
    })
}

pub(crate) fn child(bytes: &[u8], path: &[&[u8; 4]]) -> io::Result<Option<std::ops::Range<usize>>> {
    let mut range = 0..bytes.len();
    for kind in path {
        let mut found = None;
        for entry in boxes(&bytes[range.clone()]) {
            let (known, content) = entry?;
            if known == **kind {
                found = Some(range.start + content.start..range.start + content.end);
                break;
            }
        }
        match found {
            Some(content) => range = content,
            None => return Ok(None),
        }
    }
    Ok(Some(range))
}

/// The `moov` of a finished file.
pub(crate) struct Movie {
    content: Vec<u8>,
    pub timescale: u32,
    pub duration: u64,
    next_track: u32,
}

impl Movie {
    pub fn read(file: &mut (impl Read + Seek), length: u64) -> io::Result<Self> {
        let mut at = 0;
        while at + 8 <= length {
            file.seek(SeekFrom::Start(at))?;
            let mut header = [0; 16];
            file.read_exact(&mut header[..8])?;
            let (header_length, size) = match u32_at(&header, 0)? {
                0 => (8, length - at),
                1 => {
                    file.read_exact(&mut header[8..])?;
                    (16, u64_at(&header, 8)?)
                }
                size => (8, u64::from(size)),
            };
            if size < header_length || size > length - at {
                return Err(invalid("a box is longer than the file"));
            }
            if &header[4..8] == b"moov" {
                if size > MAXIMUM_MOVIE {
                    return Err(invalid("the movie's index is too long"));
                }
                let mut content = vec![0; (size - header_length) as usize];
                file.read_exact(&mut content)?;
                return Self::parse(content);
            }
            at += size;
        }
        Err(invalid("the file has no index"))
    }

    fn parse(content: Vec<u8>) -> io::Result<Self> {
        if child(&content, &[b"mvex"])?.is_some() {
            return Err(invalid("the file was never closed"));
        }
        let header = child(&content, &[b"mvhd"])?.ok_or_else(|| invalid("the index has no header"))?;
        let header = &content[header];
        let (timescale, duration) = match header.first() {
            Some(1) => (u32_at(header, 20)?, u64_at(header, 24)?),
            _ => (u32_at(header, 12)?, u64::from(u32_at(header, 16)?)),
        };
        let next_track = u32_at(header, header.len().saturating_sub(4))?;
        Ok(Self { timescale, duration, next_track, content })
    }

    pub fn tracks(&self) -> impl Iterator<Item = io::Result<&[u8]>> {
        boxes(&self.content).filter_map(|entry| match entry {
            Ok((kind, content)) => (&kind == b"trak").then(|| Ok(&self.content[content])),
            Err(error) => Some(Err(error)),
        })
    }
}

/// Moves where the track's chunks are by `distance`.
fn shift(track: &mut [u8], distance: u64) -> io::Result<()> {
    const TABLE: [&[u8; 4]; 3] = [b"mdia", b"minf", b"stbl"];
    if let Some(range) = child(track, &[TABLE[0], TABLE[1], TABLE[2], b"co64"])? {
        let count = u32_at(&track[range.clone()], 4)? as usize;
        for index in 0..count {
            let at = range.start + 8 + index * 8;
            let moved = u64_at(track, at)?.checked_add(distance).ok_or_else(|| invalid("a chunk is out of reach"))?;
            track[at..at + 8].copy_from_slice(&moved.to_be_bytes());
        }
        return Ok(());
    }
    let range = child(track, &[TABLE[0], TABLE[1], TABLE[2], b"stco"])?;
    let range = range.ok_or_else(|| invalid("a track has no chunks"))?;
    let count = u32_at(&track[range.clone()], 4)? as usize;
    for index in 0..count {
        let at = range.start + 8 + index * 4;
        let moved = u32::try_from(u64::from(u32_at(track, at)?) + distance);
        let moved = moved.map_err(|_| invalid("a chunk is out of reach"))?;
        track[at..at + 4].copy_from_slice(&moved.to_be_bytes());
    }
    Ok(())
}

/// A sound track as track `number` of another movie, `start` of its ticks after the beginning.
/// `ticks` turns the track's old movie ticks into that movie's.
fn placed(track: &[u8], number: u32, start: u64, ticks: impl Fn(u64) -> u64) -> io::Result<Vec<u8>> {
    let header = child(track, &[b"tkhd"])?.ok_or_else(|| invalid("a track has no header"))?;
    let header = &track[header];
    let duration = ticks(match header.first() {
        Some(1) => u64_at(header, 28)?,
        _ => u64::from(u32_at(header, 20)?),
    });
    // Whether it plays unasked, how loud it is, where and how big it shows.
    let flags = u32_at(header, 0)? & 0x00ff_ffff;
    let shown = header.len().checked_sub(52).and_then(|at| header.get(at..));
    let shown = shown.ok_or_else(|| invalid("a track's header ends early"))?;
    let mut edits = Vec::new();
    if let Some(list) = child(track, &[b"edts", b"elst"])? {
        let list = &track[list];
        let long = list.first() == Some(&1);
        for index in 0..u32_at(list, 4)? as usize {
            edits.push(if long {
                let at = 8 + index * 20;
                (ticks(u64_at(list, at)?), u64_at(list, at + 8)?, u32_at(list, at + 16)?)
            } else {
                let at = 8 + index * 12;
                let media = u32_at(list, at + 4)? as i32;
                (ticks(u64::from(u32_at(list, at)?)), i64::from(media) as u64, u32_at(list, at + 8)?)
            });
        }
    }
    if edits.is_empty() {
        edits.push((duration, 0, 0x0001_0000));
    }
    if start > 0 {
        edits.insert(0, (start, u64::MAX, 0x0001_0000)); // media time -1: an empty edit
    }
    let list = edits.iter().fold(Body::default().u32(edits.len() as u32), |body, &(length, media, rate)| {
        body.u64(length).u64(media).u32(rate)
    });
    let header = Body::default().u64(0).u64(0).u32(number).zeros(4).u64(start + duration).bytes(shown);
    let mut result = full(b"tkhd", 1, flags, &header.0);
    result.extend(boxed(b"edts", &full(b"elst", 1, 0, &list.0)));
    for entry in boxes(track) {
        let (kind, content) = entry?;
        if &kind != b"tkhd" && &kind != b"edts" {
            result.extend(boxed(&kind, &track[content]));
        }
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    const TABLE: [&[u8; 4]; 3] = [b"mdia", b"minf", b"stbl"];

    fn write(path: &Path, packets: &[&[u8]], frames: u64) {
        let mut file = AacFile::start(File::create(path).unwrap(), 48_000, 2, 1_024).unwrap();
        packets.iter().for_each(|packet| file.append(packet).unwrap());
        file.finish(&[0x11, 0x90], 1_024, frames).unwrap();
    }

    /// The bytes the track's only chunk holds.
    fn samples(file: &[u8], track: &[u8]) -> Vec<u8> {
        let table = |kind| &track[child(track, &[TABLE[0], TABLE[1], TABLE[2], kind]).unwrap().unwrap()];
        let start = u64_at(table(b"co64"), 8).unwrap() as usize;
        let sizes = table(b"stsz");
        let count = u32_at(sizes, 8).unwrap() as usize;
        let length: u32 = (0..count).map(|index| u32_at(sizes, 12 + index * 4).unwrap()).sum();
        file[start..start + length as usize].to_vec()
    }

    #[test]
    fn a_joined_file_has_both_tracks_with_their_samples_and_the_sound_at_its_time() {
        let folder = tempfile::tempdir().unwrap();
        let path = |name| folder.path().join(name);
        write(&path("first.mp4"), &[b"pictures", b"more"], 48_000);
        write(&path("sound.m4a"), &[b"sound"], 48_000);
        let length = join_sound(&path("first.mp4"), &path("sound.m4a"), 500_000_000, &path("joined.mp4")).unwrap();

        let file = std::fs::read(path("joined.mp4")).unwrap();
        assert_eq!(length, file.len() as u64);
        let movie = Movie::read(&mut io::Cursor::new(&file), length).unwrap();
        assert_eq!((movie.timescale, movie.duration, movie.next_track), (TIMESCALE, 135_000, 3));
        let tracks: Vec<&[u8]> = movie.tracks().map(Result::unwrap).collect();
        assert_eq!(tracks.len(), 2);
        assert_eq!(samples(&file, tracks[0]), b"picturesmore");
        assert_eq!(samples(&file, tracks[1]), b"sound");

        let edits = &tracks[1][child(tracks[1], &[b"edts", b"elst"]).unwrap().unwrap()];
        let edit = |index: usize| (u64_at(edits, 8 + index * 20).unwrap(), u64_at(edits, 16 + index * 20).unwrap());
        assert_eq!((u32_at(edits, 4).unwrap(), edit(0), edit(1)), (2, (45_000, u64::MAX), (90_000, 1_024)));
    }

    #[test]
    fn a_file_without_an_index_or_with_a_broken_one_is_refused() {
        let folder = tempfile::tempdir().unwrap();
        let path = |name| folder.path().join(name);
        write(&path("sound.m4a"), &[b"sound"], 1_024);
        let whole = std::fs::read(path("sound.m4a")).unwrap();
        for length in [0, 20, whole.len() - 1] {
            std::fs::write(path("cut.mp4"), &whole[..length]).unwrap();
            assert!(join_sound(&path("cut.mp4"), &path("sound.m4a"), 0, &path("joined.mp4")).is_err(), "{length}");
        }
    }
}
