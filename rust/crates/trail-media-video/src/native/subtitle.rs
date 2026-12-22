//! A subtitle track (3GPP timed text, `tx3g`) written next to a video by the same writer,
//! interleaved with the picture by the caller (`pump` after each picture and while the picture
//! waits, `drain` at the end). It is not enabled by default: a player offers it, never forces it on
//! the picture.
//!
//! Its samples cover the whole video: a caption's text while it is said and an empty sample between
//! captions, so one never stays on screen past its end. A failure drops the captions, keeps the
//! video and logs the cause.

use std::ffi::c_void;
use std::ptr::{self, NonNull};
use std::thread;
use std::time::Duration;

use objc2::rc::Retained;
use objc2_av_foundation::{AVAssetWriter, AVAssetWriterInput, AVMediaTypeSubtitle};
use objc2_core_foundation::{CFDictionary, CFNumber, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMBlockBuffer, CMFormatDescription, CMSampleBuffer, CMSampleTimingInfo, kCMMediaType_Subtitle,
    kCMTextFormatDescriptionColor_Alpha, kCMTextFormatDescriptionColor_Blue, kCMTextFormatDescriptionColor_Green,
    kCMTextFormatDescriptionColor_Red, kCMTextFormatDescriptionExtension_BackgroundColor,
    kCMTextFormatDescriptionExtension_DefaultStyle, kCMTextFormatDescriptionExtension_DefaultTextBox,
    kCMTextFormatDescriptionExtension_DisplayFlags, kCMTextFormatDescriptionExtension_FontTable,
    kCMTextFormatDescriptionExtension_HorizontalJustification, kCMTextFormatDescriptionExtension_VerticalJustification,
    kCMTextFormatDescriptionRect_Bottom, kCMTextFormatDescriptionRect_Left, kCMTextFormatDescriptionRect_Right,
    kCMTextFormatDescriptionRect_Top, kCMTextFormatDescriptionStyle_EndChar, kCMTextFormatDescriptionStyle_Font,
    kCMTextFormatDescriptionStyle_FontFace, kCMTextFormatDescriptionStyle_FontSize,
    kCMTextFormatDescriptionStyle_ForegroundColor, kCMTextFormatDescriptionStyle_StartChar, kCMTextFormatType_3GText,
};
use trail_logging::LogValue;
use trail_media_drawing::VideoCaption;

use super::{time, writer};
use crate::LOG;
use crate::export_queue::Cancellation;

pub(crate) struct CaptionTrack {
    input: Retained<AVAssetWriterInput>,
    samples: Vec<CFRetained<CMSampleBuffer>>,
    next: usize,
    finished: bool,
}

impl CaptionTrack {
    /// Adds the track to `to`; call before the writer starts. `None` when there is nothing to
    /// show, or (logged) when the writer cannot take it.
    pub(crate) fn attach(captions: &[VideoCaption], duration: f64, to: &AVAssetWriter) -> Option<Self> {
        if captions.is_empty() {
            return None;
        }
        match Self::open(captions, duration, to) {
            Ok(track) => Some(track),
            Err(error) => {
                LOG.debug("Video export without captions", &[("error", LogValue::private(error))]);
                None
            }
        }
    }

    fn open(captions: &[VideoCaption], duration: f64, to: &AVAssetWriter) -> Result<Self, String> {
        let format = format_description()?;
        // SAFETY: a constant string the framework exports for the life of the process.
        let media_type = unsafe { AVMediaTypeSubtitle }.ok_or("the subtitle media type is missing")?;
        // SAFETY: no settings pass the samples through as the format hint describes them.
        let input = unsafe {
            AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings_sourceFormatHint(
                media_type,
                None,
                Some(&format),
            )
        };
        // SAFETY: the input is new.
        unsafe {
            input.setMarksOutputTrackAsEnabled(false);
            input.setExpectsMediaDataInRealTime(false);
        }
        // SAFETY: both are alive.
        if !unsafe { to.canAddInput(&input) } {
            return Err("caption input".to_owned());
        }
        let mut samples = Vec::new();
        for (text, start, end) in timeline(captions, duration) {
            samples.push(sample(&text, start, end, &format)?);
        }
        // SAFETY: checked above.
        unsafe { to.addInput(&input) };
        Ok(Self { input, samples, next: 0, finished: false })
    }

    /// Writes as many captions as the writer takes now. There is no time limit: the writer holds
    /// the picture until this track has samples past it, and a caption sample can span seconds, so
    /// a limit on the picture's clock would leave the writer waiting for samples never given.
    pub(crate) fn pump(&mut self) {
        if self.finished {
            return;
        }
        // SAFETY: the input and samples are alive.
        unsafe {
            while self.input.isReadyForMoreMediaData() {
                let Some(sample) = self.samples.get(self.next) else {
                    self.input.markAsFinished();
                    self.finished = true;
                    return;
                };
                if !self.input.appendSampleBuffer(sample) {
                    LOG.debug("Video export captions dropped: writer refused a caption sample", &[]);
                    self.input.markAsFinished();
                    self.finished = true;
                    return;
                }
                self.next += 1;
            }
        }
    }

    /// Writes the rest of the captions.
    pub(crate) fn drain(&mut self, to: &AVAssetWriter, cancellation: &Cancellation) -> Result<(), String> {
        while !self.finished {
            if cancellation.is_cancelled() {
                return Err("cancelled".to_owned());
            }
            // A writer that failed or was cancelled never takes another sample.
            if !writer::is_writing(to) {
                self.finished = true;
                return Err(writer::failure(to));
            }
            self.pump();
            if !self.finished {
                thread::sleep(Duration::from_millis(5));
            }
        }
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn is_finished(&self) -> bool {
        self.finished
    }

    /// Stops after the export failed or was cancelled.
    pub(crate) fn cancel(&mut self) {
        self.finished = true;
    }
}

fn milliseconds(seconds: f64) -> i64 {
    (seconds * 1_000.0).round() as i64
}

/// The texts of the track in milliseconds, without gaps, so captions in a row share the instant
/// between them.
pub(crate) fn timeline(captions: &[VideoCaption], duration: f64) -> Vec<(String, i64, i64)> {
    let mut samples = Vec::new();
    let mut cursor = 0;
    for caption in captions {
        let start = milliseconds(caption.start).max(cursor);
        let end = milliseconds(caption.end);
        if end <= start {
            continue;
        }
        if start > cursor {
            samples.push((String::new(), cursor, start));
        }
        samples.push((caption.text.clone(), start, end));
        cursor = end;
    }
    let last = milliseconds(duration);
    if last > cursor {
        samples.push((String::new(), cursor, last));
    }
    samples
}

/// A `tx3g` sample's bytes: a big-endian 16-bit length, then the UTF-8 text, at most what the
/// length holds, cut between characters.
pub(crate) fn payload(text: &str) -> Vec<u8> {
    let mut length = text.len().min(usize::from(u16::MAX));
    while !text.is_char_boundary(length) {
        length -= 1;
    }
    let mut bytes = (length as u16).to_be_bytes().to_vec();
    bytes.extend_from_slice(&text.as_bytes()[..length]);
    bytes
}

fn dictionary(entries: &[(&CFString, &CFType)]) -> CFRetained<CFDictionary<CFString, CFType>> {
    let keys: Vec<&CFString> = entries.iter().map(|(key, _)| *key).collect();
    let values: Vec<&CFType> = entries.iter().map(|(_, value)| *value).collect();
    CFDictionary::from_slices(&keys, &values)
}

fn format_description() -> Result<CFRetained<CMFormatDescription>, String> {
    let zero = CFNumber::new_i32(0);
    let one = CFNumber::new_i32(1);
    let minus_one = CFNumber::new_i32(-1);
    let full = CFNumber::new_i32(255);
    let size = CFNumber::new_i32(18);
    let font = CFString::from_static_str("Sans-Serif");
    // SAFETY: constant strings the framework exports for the life of the process.
    unsafe {
        let colors = |value: &CFType| {
            dictionary(&[
                (kCMTextFormatDescriptionColor_Red, value),
                (kCMTextFormatDescriptionColor_Green, value),
                (kCMTextFormatDescriptionColor_Blue, value),
                (kCMTextFormatDescriptionColor_Alpha, value),
            ])
        };
        let white = colors(&full);
        let clear = colors(&zero);
        let text_box = dictionary(&[
            (kCMTextFormatDescriptionRect_Top, &zero),
            (kCMTextFormatDescriptionRect_Left, &zero),
            (kCMTextFormatDescriptionRect_Bottom, &zero),
            (kCMTextFormatDescriptionRect_Right, &zero),
        ]);
        let style = dictionary(&[
            (kCMTextFormatDescriptionStyle_StartChar, &zero),
            (kCMTextFormatDescriptionStyle_EndChar, &zero),
            (kCMTextFormatDescriptionStyle_Font, &one),
            (kCMTextFormatDescriptionStyle_FontFace, &zero),
            (kCMTextFormatDescriptionStyle_ForegroundColor, white.as_opaque()),
            (kCMTextFormatDescriptionStyle_FontSize, &size),
        ]);
        let fonts = dictionary(&[(&CFString::from_static_str("1"), &font)]);
        let extensions = dictionary(&[
            (kCMTextFormatDescriptionExtension_DisplayFlags, &zero),
            (kCMTextFormatDescriptionExtension_BackgroundColor, clear.as_opaque()),
            (kCMTextFormatDescriptionExtension_DefaultTextBox, text_box.as_opaque()),
            (kCMTextFormatDescriptionExtension_DefaultStyle, style.as_opaque()),
            (kCMTextFormatDescriptionExtension_HorizontalJustification, &one),
            (kCMTextFormatDescriptionExtension_VerticalJustification, &minus_one),
            (kCMTextFormatDescriptionExtension_FontTable, fonts.as_opaque()),
        ]);
        let mut format: *const CMFormatDescription = ptr::null();
        let status = CMFormatDescription::create(
            None,
            kCMMediaType_Subtitle,
            kCMTextFormatType_3GText,
            Some(extensions.as_opaque()),
            NonNull::from(&mut format),
        );
        match NonNull::new(format.cast_mut()) {
            // A successful creation hands over one reference.
            Some(format) if status == 0 => Ok(CFRetained::from_raw(format)),
            _ => Err(format!("caption format {status}")),
        }
    }
}

fn sample(
    text: &str,
    start: i64,
    end: i64,
    format: &CMFormatDescription,
) -> Result<CFRetained<CMSampleBuffer>, String> {
    let mut bytes = payload(text);
    let length = bytes.len();
    let mut block: *mut CMBlockBuffer = ptr::null_mut();
    // SAFETY: a null memory block asks Core Media to allocate `length` bytes; the out pointer is a
    // live local.
    let status = unsafe {
        CMBlockBuffer::create_with_memory_block(
            None,
            ptr::null_mut(),
            length,
            None,
            ptr::null(),
            0,
            length,
            0,
            NonNull::from(&mut block),
        )
    };
    let Some(block) = NonNull::new(block).filter(|_| status == 0) else {
        return Err(format!("caption sample {status}"));
    };
    // SAFETY: a successful creation hands over one reference.
    let block = unsafe { CFRetained::from_raw(block) };
    // SAFETY: the block holds `length` bytes, as does the source.
    let status = unsafe {
        CMBlockBuffer::replace_data_bytes(NonNull::from(bytes.as_mut_slice()).cast::<c_void>(), &block, 0, length)
    };
    if status != 0 {
        return Err(format!("caption sample {status}"));
    }
    let timing = CMSampleTimingInfo {
        duration: time::milliseconds(end - start),
        presentationTimeStamp: time::milliseconds(start),
        decodeTimeStamp: time::invalid(),
    };
    let mut sample: *mut CMSampleBuffer = ptr::null_mut();
    // SAFETY: one timing and one size for the one sample, all live locals for the call.
    let status = unsafe {
        CMSampleBuffer::create(
            None,
            Some(&block),
            true,
            None,
            ptr::null_mut(),
            Some(format),
            1,
            1,
            &timing,
            1,
            &length,
            NonNull::from(&mut sample),
        )
    };
    match NonNull::new(sample) {
        // SAFETY: a successful creation hands over one reference.
        Some(sample) if status == 0 => Ok(unsafe { CFRetained::from_raw(sample) }),
        _ => Err(format!("caption sample {status}")),
    }
}
