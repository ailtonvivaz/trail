//! The device's sound of a video as the movie and the exports use it: one file on the video's
//! clock, laid at its start and cut at the video's end. A sound that cannot be read is dropped
//! (and logged); it never fails the video.

use std::path::Path;
use std::thread;
use std::time::Duration;

use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAsset, AVAssetReader, AVAssetReaderAudioMixOutput, AVAssetReaderStatus, AVAssetWriter, AVAssetWriterInput,
    AVMediaTypeAudio, AVMutableComposition,
};
use objc2_avf_audio::{
    AVEncoderBitRateKey, AVFormatIDKey, AVLinearPCMBitDepthKey, AVLinearPCMIsBigEndianKey, AVLinearPCMIsFloatKey,
    AVLinearPCMIsNonInterleaved, AVNumberOfChannelsKey, AVSampleRateKey,
};
use objc2_core_media::{CMSampleBuffer, CMTime};
use objc2_foundation::NSArray;
use trail_logging::LogValue;
use trail_runtime::VideoTimeMap;

use super::foundation::{boolean, error_text, float, key, number, settings};
use super::{asset, composition, subtitle::CaptionTrack, time, writer};
use crate::LOG;
use crate::export_queue::Cancellation;

const LINEAR_PCM: i64 = 0x6c70_636d; // 'lpcm'
const MPEG4_AAC: i64 = 0x6161_6320; // 'aac '

/// Lays the sound file on `target` as an audio track at `start_nanoseconds`, cut at `end`. An
/// error when the file has no audio or starts after the end.
pub(crate) fn insert(
    file: &Path,
    start_nanoseconds: u64,
    end: CMTime,
    target: &AVMutableComposition,
) -> Result<(), String> {
    let source_asset = asset::open(file);
    // SAFETY: a constant string the framework exports for the life of the process.
    let media_type = unsafe { AVMediaTypeAudio };
    let source = asset::tracks(&source_asset, media_type).into_iter().next().ok_or("no audio track")?;
    // SAFETY: the track is alive.
    #[allow(deprecated)]
    let range = unsafe { source.timeRange() };
    let start = time::nanoseconds(start_nanoseconds);
    if !(time::is_before(start, end) && time::is_before(time::zero(), range.duration)) {
        return Err("the sound lies outside the video".to_owned());
    }
    let length = time::minimum(range.duration, time::subtract(end, start));
    let track = composition::add_track(target, media_type).ok_or("audio track")?;
    composition::insert(&track, range.start, length, &source, start)
}

/// Carries a video's sound into an export: decodes the file laid on the video's clock to PCM and
/// writes it as AAC-LC, 48 kHz stereo, interleaved with the picture by the caller (`pump` after
/// each picture, `drain` at the end). A failure at any point drops the sound, keeps the video and
/// logs the cause.
pub(crate) struct AudioTrack {
    reader: Retained<AVAssetReader>,
    output: Retained<AVAssetReaderAudioMixOutput>,
    input: Retained<AVAssetWriterInput>,
    name: String,
    pending: Option<Retained<CMSampleBuffer>>,
    finished: bool,
}

impl AudioTrack {
    /// Opens the sound and adds its input to `writer`; call before the writer starts. `None`
    /// (logged) when the sound cannot be used: the export then has no sound.
    pub(crate) fn attach(
        file: &Path,
        start_nanoseconds: u64,
        end_nanoseconds: u64,
        time_map: Option<&VideoTimeMap>,
        to: &AVAssetWriter,
    ) -> Option<Self> {
        let name = file.file_name().unwrap_or_default().to_string_lossy().into_owned();
        match Self::open(file, start_nanoseconds, end_nanoseconds, time_map, to) {
            Ok((reader, output, input)) => Some(Self { reader, output, input, name, pending: None, finished: false }),
            Err(error) => {
                LOG.debug(
                    "Video export without sound",
                    &[("file", LogValue::private(name)), ("error", LogValue::private(error))],
                );
                None
            }
        }
    }

    #[allow(clippy::type_complexity)]
    fn open(
        file: &Path,
        start_nanoseconds: u64,
        end_nanoseconds: u64,
        time_map: Option<&VideoTimeMap>,
        to: &AVAssetWriter,
    ) -> Result<(Retained<AVAssetReader>, Retained<AVAssetReaderAudioMixOutput>, Retained<AVAssetWriterInput>), String>
    {
        let laid = composition::new();
        insert(file, start_nanoseconds, time::nanoseconds(end_nanoseconds), &laid)?;
        if let Some(map) = time_map {
            composition::apply(map, &laid);
        }
        // SAFETY: constant strings the framework exports for the life of the process.
        let (media_type, format, rate, channels, depth, is_float, big_endian, non_interleaved, bit_rate) = unsafe {
            (
                AVMediaTypeAudio.ok_or("the audio media type is missing")?,
                key(AVFormatIDKey)?,
                key(AVSampleRateKey)?,
                key(AVNumberOfChannelsKey)?,
                key(AVLinearPCMBitDepthKey)?,
                key(AVLinearPCMIsFloatKey)?,
                key(AVLinearPCMIsBigEndianKey)?,
                key(AVLinearPCMIsNonInterleaved)?,
                key(AVEncoderBitRateKey)?,
            )
        };
        let view: &AVAsset = &laid;
        let tracks = NSArray::from_retained_slice(&asset::tracks(view, Some(media_type)));
        let decoded = settings(&[
            (format, number(LINEAR_PCM)),
            (rate, float(48_000.0)),
            (channels, number(2)),
            (depth, number(32)),
            (is_float, boolean(true)),
            (big_endian, boolean(false)),
            (non_interleaved, boolean(false)),
        ]);
        let encoded = settings(&[
            (format, number(MPEG4_AAC)),
            (rate, float(48_000.0)),
            (channels, number(2)),
            (bit_rate, number(128_000)),
        ]);
        // SAFETY: the reader, output and input are new objects; the settings hold what their keys ask.
        unsafe {
            let reader = AVAssetReader::assetReaderWithAsset_error(view).map_err(|error| error_text(Some(error)))?;
            let output = AVAssetReaderAudioMixOutput::assetReaderAudioMixOutputWithAudioTracks_audioSettings(
                &tracks,
                Some(&decoded),
            );
            if !reader.canAddOutput(&output) {
                return Err("audio reader".to_owned());
            }
            reader.addOutput(&output);
            let input = AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings(media_type, Some(&encoded));
            input.setExpectsMediaDataInRealTime(false);
            if !to.canAddInput(&input) {
                return Err("audio input".to_owned());
            }
            if !reader.startReading() {
                return Err(error_text(reader.error()));
            }
            to.addInput(&input);
            Ok((reader, output, input))
        }
    }

    /// Writes the sound that lies up to `limit` on the video's clock, as far as the writer takes it.
    pub(crate) fn pump(&mut self, limit: CMTime) {
        if self.finished {
            return;
        }
        // SAFETY: the reader, output, input and samples are alive.
        while unsafe { self.input.isReadyForMoreMediaData() } {
            let Some(sample) = self.pending.take().or_else(|| unsafe { self.output.copyNextSampleBuffer() }) else {
                self.finish();
                return;
            };
            // SAFETY: as above.
            if time::is_before(limit, unsafe { sample.presentation_time_stamp() }) {
                self.pending = Some(sample);
                return;
            }
            // SAFETY: as above.
            if !unsafe { self.input.appendSampleBuffer(&sample) } {
                self.drop_after_refused_append();
                return;
            }
        }
    }

    /// Writes the rest of the sound. `subtitles` is written alongside: the writer holds the sound
    /// until the subtitle track has samples past it, so draining one before the other would wait
    /// forever.
    pub(crate) fn drain(
        &mut self,
        mut subtitles: Option<&mut CaptionTrack>,
        to: &AVAssetWriter,
        cancellation: &Cancellation,
    ) -> Result<(), String> {
        while !self.finished {
            if cancellation.is_cancelled() {
                return Err("cancelled".to_owned());
            }
            if !writer::is_writing(to) {
                return Err(writer::failure(to));
            }
            self.pump(time::positive_infinity());
            if let Some(subtitles) = subtitles.as_deref_mut() {
                subtitles.pump();
            }
            if !self.finished {
                thread::sleep(Duration::from_millis(5));
            }
        }
        Ok(())
    }

    /// Stops reading after the export failed or was cancelled.
    pub(crate) fn cancel(&mut self) {
        if self.finished {
            return;
        }
        // SAFETY: the reader is alive.
        unsafe { self.reader.cancelReading() };
        self.pending = None;
        self.finished = true;
    }

    fn finish(&mut self) {
        // SAFETY: the reader and input are alive.
        unsafe {
            if self.reader.status() == AVAssetReaderStatus::Failed {
                LOG.debug(
                    "Video export sound cut short",
                    &[
                        ("file", LogValue::private(self.name.clone())),
                        ("error", LogValue::private(error_text(self.reader.error()))),
                    ],
                );
            }
            self.input.markAsFinished();
        }
        self.finished = true;
    }

    fn drop_after_refused_append(&mut self) {
        LOG.debug(
            "Video export sound dropped: writer refused an audio sample",
            &[("file", LogValue::private(self.name.clone()))],
        );
        // SAFETY: the reader and input are alive.
        unsafe {
            self.reader.cancelReading();
            self.input.markAsFinished();
        }
        self.pending = None;
        self.finished = true;
    }
}
