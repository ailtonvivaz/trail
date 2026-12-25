//! Movies for the tests, written and read back.

use std::path::Path;

use trail_h264::H264FileDecoder;
use trail_media_drawing::Picture;
use trail_screen_recording::RecordedVideoFile;
use trail_stream::ScreenStreamCodec;

use super::output::Output;

/// A movie of one BGRA color that shows a new picture at each of `times` (seconds), and ends at
/// `end`, or with the last picture.
pub(crate) fn write_movie(file: &Path, size: (usize, usize), bgra: [u8; 4], times: &[f64], end: Option<f64>) {
    let nanoseconds = |seconds: f64| (seconds * 1e9).round() as u64;
    let [blue, green, red, alpha] = bgra;
    let pixels = [red, green, blue, alpha].repeat(size.0 * size.1);
    let picture = Picture::from_opaque(size.0, size.1, pixels).unwrap();
    let mut output = Output::create(file, size, 1_000_000).unwrap();
    for time in times {
        output.write_whole(&picture, nanoseconds(*time)).unwrap();
    }
    let end = end.or(times.last().copied()).unwrap_or(0.0);
    output.finish(nanoseconds(end), None, None, &[]).unwrap();
}

/// The media type of every track, sorted (`soun`, `sbtl`, `vide`).
pub(crate) fn track_kinds(file: &Path) -> Vec<String> {
    let bytes = std::fs::read(file).unwrap();
    // The joined files lie whole in the data, each with its own index; the movie's is the last.
    let movie = bytes.windows(4).rposition(|window| window == b"moov").unwrap();
    // A handler box: its name, version and flags, a zero, then the track's kind.
    let handlers = bytes[movie..].windows(16).filter(|window| window.starts_with(b"hdlr\0\0\0\0\0\0\0\0"));
    let mut kinds: Vec<String> = handlers.map(|window| String::from_utf8_lossy(&window[12..16]).into_owned()).collect();
    kinds.sort();
    kinds
}

/// The encoding of the pictures, as an MP4 file names it.
pub(crate) fn video_codec(file: &Path) -> Option<u32> {
    let codec = RecordedVideoFile::open(file).ok()?.codec;
    (codec == ScreenStreamCodec::H264).then(|| u32::from_be_bytes(*b"avc1"))
}

/// Each decoded picture's time in seconds and its green byte at `x`, `y` (rows from the top).
pub(crate) fn greens(file: &Path, x: usize, y: usize) -> Vec<(f64, u8)> {
    let mut video = RecordedVideoFile::open(file).unwrap();
    let mut decoder = H264FileDecoder::open(&video.configuration).unwrap();
    let pictures = video.pictures.clone();
    let mut decoded = Vec::new();
    for picture in &pictures {
        let next = decoder.pictures();
        decoded.extend(decoder.decode(&video.payload(picture).unwrap(), next).unwrap());
    }
    let next = decoder.pictures();
    decoded.extend(decoder.finish(next).unwrap());
    assert_eq!(decoded.len(), pictures.len());
    let green = |picture: &trail_h264::DecodedPicture| picture.rgba[(y * picture.width + x) * 4 + 1];
    pictures.iter().zip(&decoded).map(|(place, picture)| (place.at_nanoseconds as f64 / 1e9, green(picture))).collect()
}
