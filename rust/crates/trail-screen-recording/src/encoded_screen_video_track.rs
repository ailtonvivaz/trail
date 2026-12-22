//! One segment of a video: the stream's own access units in an MP4, never decoded or encoded again.

use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use bytes::Bytes;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ScreenPixelSize, ScreenVideoStillness};
use trail_stream::ScreenStreamCodec;

use crate::decoder_configuration::EncodedVideoFormat;
use crate::mp4;

pub(crate) static LOG: Logger = Logger::new(Area::Media, "recording");

const MINIMUM_SAMPLE_TICKS: u64 = mp4::TIMESCALE as u64 / 1_000;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct EncodedScreenVideoTrackStatistics {
    pub written_frames: u64,
    pub skipped_frames: u64,
    pub written_bytes: u64,
}

struct PendingSample {
    payload: Bytes,
    is_keyframe: bool,
    /// Nanoseconds on the video's clock.
    time: u64,
}

fn ticks(nanoseconds: u64) -> u64 {
    (u128::from(nanoseconds) * u128::from(mp4::TIMESCALE) / 1_000_000_000) as u64
}

fn writer_error(message: &'static str, cause: &io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).detail("cause", cause.to_string())
}

/// Every access unit is written on the video's monotonic clock, with a one-sample lookahead so each
/// sample (a still screen's lone keyframe included) lasts exactly until the next. While recording
/// the file is a fragmented MP4, one fragment per sample, readable if the daemon never closes it;
/// `finish` rewrites it with a sample table and puts that in its place at once.
///
/// Pictures are not decoded, so with `stillness` every one counts as a change: nothing unseen is
/// ever cut.
pub struct EncodedScreenVideoTrack {
    path: PathBuf,
    codec: ScreenStreamCodec,
    configuration: Bytes,
    format: EncodedVideoFormat,
    start_nanoseconds: u64,
    stillness: Option<Arc<ScreenVideoStillness>>,
    file: Option<File>,
    /// Bytes of whole boxes in the file.
    length: u64,
    samples: Vec<mp4::Sample>,
    /// Where the first sample shows, in ticks on the video's clock.
    first_ticks: u64,
    media_ticks: u64,
    pending: Option<PendingSample>,
    last_accepted: Option<u64>,
    statistics: EncodedScreenVideoTrackStatistics,
    failed: Option<TrailError>,
}

impl EncodedScreenVideoTrack {
    /// `start_nanoseconds` is the monotonic instant of the video's zero.
    pub fn new(
        path: PathBuf,
        codec: ScreenStreamCodec,
        configuration: Bytes,
        visible_size: Option<ScreenPixelSize>,
        start_nanoseconds: u64,
        stillness: Option<Arc<ScreenVideoStillness>>,
    ) -> TrailResult<Self> {
        let format = EncodedVideoFormat::read(codec, &configuration, visible_size)?;
        let file = File::create(&path).map_err(|e| writer_error("The video segment file could not be opened.", &e))?;
        Ok(Self {
            path,
            codec,
            configuration,
            format,
            start_nanoseconds,
            stillness,
            file: Some(file),
            length: 0,
            samples: Vec::new(),
            first_ticks: 0,
            media_ticks: 0,
            pending: None,
            last_accepted: None,
            statistics: EncodedScreenVideoTrackStatistics::default(),
            failed: None,
        })
    }

    pub fn codec(&self) -> ScreenStreamCodec {
        self.codec
    }

    pub fn configuration(&self) -> &Bytes {
        &self.configuration
    }

    pub fn visible_size(&self) -> ScreenPixelSize {
        self.format.visible_size
    }

    fn picture_changed(&self, time: u64) {
        if let Some(stillness) = &self.stillness {
            stillness.picture_changed(time);
        }
    }

    /// Admits one length-prefixed access unit and writes the one held before it. Returns the
    /// error that ended the writer, if one did.
    pub fn append(&mut self, payload: Bytes, is_keyframe: bool, captured_at_nanoseconds: u64) -> Option<TrailError> {
        if let Some(failed) = &self.failed {
            return Some(failed.clone());
        }
        let time = captured_at_nanoseconds.saturating_sub(self.start_nanoseconds);
        if !EncodedVideoFormat::contains_only_bounded_nal_units(&payload, self.format.nal_unit_header_length) {
            self.statistics.skipped_frames += 1;
            self.picture_changed(time);
            LOG.debug("Skipped malformed AVCC access unit in video recording", &[]);
            return None;
        }
        self.picture_changed(time);
        if self.last_accepted.is_some_and(|last| time <= last) {
            self.statistics.skipped_frames += 1;
            return None;
        }
        if let Some(previous) = self.pending.take() {
            let duration = ticks(time).saturating_sub(ticks(previous.time));
            if let Some(error) = self.write(previous, duration) {
                return Some(error);
            }
        }
        self.pending = Some(PendingSample { payload, is_keyframe, time });
        self.last_accepted = Some(time);
        None
    }

    fn track(&self) -> mp4::Track<'_> {
        mp4::Track {
            codec: self.codec,
            configuration: &self.configuration,
            coded_size: self.format.coded_size,
            visible_size: self.format.visible_size,
            start_ticks: self.first_ticks,
        }
    }

    fn write(&mut self, sample: PendingSample, duration: u64) -> Option<TrailError> {
        let duration = u32::try_from(duration.max(MINIMUM_SAMPLE_TICKS)).unwrap_or(u32::MAX);
        let mut bytes = Vec::new();
        if self.samples.is_empty() {
            self.first_ticks = ticks(sample.time);
            bytes = mp4::file_type();
            bytes.extend(mp4::movie(&self.track(), &[], true));
        }
        let mut written =
            mp4::Sample { offset: 0, size: sample.payload.len() as u32, duration, is_sync: sample.is_keyframe };
        let sequence = self.samples.len() as u32 + 1;
        bytes.extend(mp4::fragment(sequence, self.media_ticks, &written));
        bytes.extend(mp4::data_header(written.size));
        written.offset = self.length + bytes.len() as u64;
        bytes.extend_from_slice(&sample.payload);

        let file = self.file.as_mut()?;
        if let Err(cause) = file.write_all(&bytes) {
            self.statistics.skipped_frames += 1;
            // Cuts off a half-written fragment, so what came before still plays.
            if let Err(error) = file.set_len(self.length) {
                LOG.debug("Partial video fragment could not be cut off", &[("cause", LogValue::error(&error))]);
            }
            let error = writer_error("The video writer failed while recording.", &cause);
            LOG.debug("Encoded video writer failed", &[("cause", LogValue::error(&error))]);
            self.failed = Some(error.clone());
            return Some(error);
        }
        self.length += bytes.len() as u64;
        self.media_ticks += u64::from(duration);
        self.samples.push(written);
        self.statistics.written_frames += 1;
        None
    }

    /// Writes the held sample, lasting until `stop_nanoseconds`, and closes the file. A segment
    /// without a picture leaves no file.
    pub fn finish(mut self, stop_nanoseconds: u64) -> EncodedScreenVideoTrackStatistics {
        let stop = stop_nanoseconds.saturating_sub(self.start_nanoseconds);
        if let Some(last) = self.pending.take()
            && self.failed.is_none()
        {
            let duration = ticks(stop).saturating_sub(ticks(last.time));
            // A failure is logged where it happens; what was written before it is kept.
            self.write(last, duration);
        }
        self.file = None;
        if self.samples.is_empty() {
            if let Err(error) = fs::remove_file(&self.path) {
                LOG.debug("Empty video segment file could not be removed", &[("cause", LogValue::error(&error))]);
            }
            return self.statistics;
        }
        if self.failed.is_none() {
            let partial = self.path.with_extension("mp4.finishing");
            if let Err(error) = self.write_finished(&partial).and_then(|()| fs::rename(&partial, &self.path)) {
                // The fragmented file stays as it was, and plays.
                LOG.debug("Encoded video segment did not close cleanly", &[("cause", LogValue::error(&error))]);
                if let Err(error) = fs::remove_file(&partial)
                    && error.kind() != io::ErrorKind::NotFound
                {
                    LOG.debug("Partial video segment could not be removed", &[("cause", LogValue::error(&error))]);
                }
            }
        }
        match fs::metadata(&self.path) {
            Ok(metadata) => self.statistics.written_bytes = metadata.len(),
            Err(error) => LOG.debug("Video segment size could not be read", &[("cause", LogValue::error(&error))]),
        }
        self.statistics
    }

    fn write_finished(&self, path: &Path) -> io::Result<()> {
        let mut source = File::open(&self.path)?;
        let mut target = io::BufWriter::new(File::create(path)?);
        let head = mp4::file_type();
        let data: u64 = self.samples.iter().map(|sample| u64::from(sample.size)).sum();
        let header = mp4::large_data_header(data);
        target.write_all(&head)?;
        target.write_all(&header)?;

        let mut offset = (head.len() + header.len()) as u64;
        let mut samples = Vec::with_capacity(self.samples.len());
        for sample in &self.samples {
            source.seek(SeekFrom::Start(sample.offset))?;
            let copied = io::copy(&mut (&mut source).take(u64::from(sample.size)), &mut target)?;
            if copied != u64::from(sample.size) {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            samples.push(mp4::Sample { offset, ..*sample });
            offset += copied;
        }
        target.write_all(&mp4::movie(&self.track(), &samples, false))?;
        target.into_inner().map_err(io::IntoInnerError::into_error)?.sync_all()
    }
}
