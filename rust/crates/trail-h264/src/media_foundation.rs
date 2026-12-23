//! H.264 through Media Foundation, the codec Windows brings.
//!
//! `mfplat.dll` is loaded when an encoder opens: the editions of Windows without it encode with
//! OpenH264, and a program linked to it would not start there.
#![allow(unsafe_code)]

use std::mem::ManuallyDrop;

use libloading::os::windows::{LOAD_LIBRARY_SEARCH_SYSTEM32, Library, Symbol};
use trail_android_stream::H264EncoderConfiguration;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;
use windows::Win32::Media::MediaFoundation::{
    CODECAPI_AVEncCommonMeanBitRate, CODECAPI_AVEncCommonRateControlMode, CODECAPI_AVEncMPVDefaultBPictureCount,
    CODECAPI_AVEncMPVGOPSize, CODECAPI_AVEncVideoForceKeyFrame, CODECAPI_AVLowLatencyMode, ICodecAPI, IMFActivate,
    IMFMediaBuffer, IMFMediaType, IMFSample, IMFTransform, MF_E_NOTACCEPTING, MF_E_TRANSFORM_NEED_MORE_INPUT,
    MF_E_TRANSFORM_STREAM_CHANGE, MF_MT_AVG_BITRATE, MF_MT_DEFAULT_STRIDE, MF_MT_FRAME_RATE, MF_MT_FRAME_SIZE,
    MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE, MF_MT_MPEG_SEQUENCE_HEADER, MF_MT_MPEG2_PROFILE, MF_MT_PIXEL_ASPECT_RATIO,
    MF_MT_SUBTYPE, MF_MT_TRANSFER_FUNCTION, MF_MT_VIDEO_NOMINAL_RANGE, MF_MT_VIDEO_PRIMARIES, MF_MT_YUV_MATRIX,
    MF_VERSION, MFMediaType_Video, MFNominalRange_16_235, MFSTARTUP_LITE, MFT_CATEGORY_VIDEO_ENCODER,
    MFT_ENUM_FLAG_LOCALMFT, MFT_ENUM_FLAG_SORTANDFILTER, MFT_ENUM_FLAG_SYNCMFT, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING,
    MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_OUTPUT_DATA_BUFFER, MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES,
    MFT_OUTPUT_STREAM_PROVIDES_SAMPLES, MFT_REGISTER_TYPE_INFO, MFVideoFormat_H264, MFVideoFormat_NV12,
    MFVideoInterlace_Progressive, MFVideoPrimaries_BT709, MFVideoTransFunc_709, MFVideoTransferMatrix_BT709,
    eAVEncCommonRateControlMode_CBR, eAVEncH264VProfile_Main,
};
use windows::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoTaskMemFree, CoUninitialize};
use windows::Win32::System::Variant::VARIANT;
use windows::core::{Error, GUID, HRESULT, Interface};

use crate::color::{Chroma, Planes, convert};
use crate::picture::Pixels;
use crate::worker::{Engine, LOG, encoder_failure};

/// Media Foundation counts time in 100 ns.
const UNITS_PER_SECOND: u64 = 10_000_000;
const SEQUENCE_PARAMETER_SET: u8 = 7;
const IDR_PICTURE: u8 = 5;

type Startup = unsafe extern "system" fn(u32, u32) -> HRESULT;
type Shutdown = unsafe extern "system" fn() -> HRESULT;
type Enumerate = unsafe extern "system" fn(
    GUID,
    u32,
    *const MFT_REGISTER_TYPE_INFO,
    *const MFT_REGISTER_TYPE_INFO,
    *mut *mut Option<IMFActivate>,
    *mut u32,
) -> HRESULT;
type CreateMediaType = unsafe extern "system" fn(*mut Option<IMFMediaType>) -> HRESULT;
type CreateSample = unsafe extern "system" fn(*mut Option<IMFSample>) -> HRESULT;
type CreateMemoryBuffer = unsafe extern "system" fn(u32, *mut Option<IMFMediaBuffer>) -> HRESULT;

/// COM on this thread, from here until it is dropped.
struct Apartment;

impl Apartment {
    fn enter() -> TrailResult<Self> {
        // SAFETY: the thread belongs to the encoder and leaves the apartment when this is dropped.
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.ok().map_err(unavailable("CoInitializeEx"))?;
        Ok(Self)
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: balances the call that made this value, on the same thread.
        unsafe { CoUninitialize() };
    }
}

/// The platform, started. The library stays until the last call to it.
struct MediaFoundation {
    shutdown: Symbol<Shutdown>,
    enumerate: Symbol<Enumerate>,
    create_media_type: Symbol<CreateMediaType>,
    create_sample: Symbol<CreateSample>,
    create_memory_buffer: Symbol<CreateMemoryBuffer>,
    _library: Library,
}

impl MediaFoundation {
    fn start() -> TrailResult<Self> {
        let missing = |error: libloading::Error| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "This Windows does not have Media Foundation.")
                .detail("cause", error.to_string())
        };
        // SAFETY: a library of the system, from the system's own folder, and the signatures are those
        // `mfapi.h` declares.
        unsafe {
            let library = Library::load_with_flags("mfplat.dll", LOAD_LIBRARY_SEARCH_SYSTEM32).map_err(missing)?;
            let startup: Symbol<Startup> = library.get(b"MFStartup\0").map_err(missing)?;
            let shutdown = library.get(b"MFShutdown\0").map_err(missing)?;
            let enumerate = library.get(b"MFTEnumEx\0").map_err(missing)?;
            let create_media_type = library.get(b"MFCreateMediaType\0").map_err(missing)?;
            let create_sample = library.get(b"MFCreateSample\0").map_err(missing)?;
            let create_memory_buffer = library.get(b"MFCreateMemoryBuffer\0").map_err(missing)?;
            startup(MF_VERSION, MFSTARTUP_LITE).ok().map_err(unavailable("MFStartup"))?;
            Ok(Self { shutdown, enumerate, create_media_type, create_sample, create_memory_buffer, _library: library })
        }
    }

    /// The first encoder that takes NV12 and answers in the call that asks.
    fn encoder(&self) -> TrailResult<IMFTransform> {
        let input = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: MFVideoFormat_NV12 };
        let output = MFT_REGISTER_TYPE_INFO { guidMajorType: MFMediaType_Video, guidSubtype: MFVideoFormat_H264 };
        let flags = MFT_ENUM_FLAG_SYNCMFT.0 | MFT_ENUM_FLAG_LOCALMFT.0 | MFT_ENUM_FLAG_SORTANDFILTER.0;
        let (mut found, mut count) = (std::ptr::null_mut(), 0);
        // SAFETY: both descriptions live through the call, which writes the list and its length.
        unsafe { (self.enumerate)(MFT_CATEGORY_VIDEO_ENCODER, flags as u32, &input, &output, &mut found, &mut count) }
            .ok()
            .map_err(unavailable("MFTEnumEx"))?;
        let mut encoders = Vec::new();
        if !found.is_null() {
            for index in 0..count as usize {
                // SAFETY: the list has `count` entries, each read once and owned from then on.
                encoders.extend(unsafe { found.add(index).read() });
            }
            // SAFETY: the list itself is the caller's to free.
            unsafe { CoTaskMemFree(Some(found.cast_const().cast())) };
        }
        let mut refusal = TrailError::new(TrailErrorCode::CapabilityUnavailable, "This Windows has no H.264 encoder.");
        for encoder in encoders {
            // SAFETY: a live activation object; the result is asked for by its own interface.
            match unsafe { encoder.ActivateObject::<IMFTransform>() } {
                Ok(transform) => return Ok(transform),
                Err(error) => refusal = unavailable("ActivateObject")(error),
            }
        }
        Err(refusal)
    }

    fn media_type(&self) -> windows::core::Result<IMFMediaType> {
        let mut made = None;
        // SAFETY: writes one interface pointer, owned by `made`.
        unsafe { (self.create_media_type)(&mut made) }.ok()?;
        made.ok_or_else(Error::empty)
    }

    /// A sample with one buffer of `size` bytes.
    fn sample(&self, size: u32) -> windows::core::Result<(IMFSample, IMFMediaBuffer)> {
        let (mut sample, mut buffer) = (None, None);
        // SAFETY: each writes one interface pointer, owned by its variable.
        unsafe {
            (self.create_sample)(&mut sample).ok()?;
            (self.create_memory_buffer)(size, &mut buffer).ok()?;
        }
        let (sample, buffer) = (sample.ok_or_else(Error::empty)?, buffer.ok_or_else(Error::empty)?);
        // SAFETY: both are live; the sample keeps its own reference to the buffer.
        unsafe { sample.AddBuffer(&buffer)? };
        Ok((sample, buffer))
    }
}

impl Drop for MediaFoundation {
    fn drop(&mut self) {
        // SAFETY: balances the start, after everything made with the platform is gone.
        if let Err(error) = unsafe { (self.shutdown)() }.ok() {
            LOG.debug("media_foundation_shutdown_failed", &[("cause", LogValue::error(&error))]);
        }
    }
}

/// The fields are dropped in order: the encoder, then the platform, then COM.
pub(crate) struct MediaFoundationEngine {
    transform: IMFTransform,
    /// The encoder's settings while it runs.
    codec: ICodecAPI,
    frame_rate: u64,
    width: usize,
    height: usize,
    /// How large a sample for an access unit must be; `None` when the encoder brings its own.
    output_size: Option<u32>,
    /// The parameter sets, for a key frame that comes without them.
    parameter_sets: Vec<u8>,
    platform: MediaFoundation,
    _apartment: Apartment,
}

impl MediaFoundationEngine {
    /// Both sizes are even.
    pub(crate) fn open(width: usize, height: usize, configuration: &H264EncoderConfiguration) -> TrailResult<Self> {
        let apartment = Apartment::enter()?;
        let platform = MediaFoundation::start()?;
        let transform = platform.encoder()?;
        let codec: ICodecAPI = transform.cast().map_err(unavailable("ICodecAPI"))?;
        let constant = eAVEncCommonRateControlMode_CBR.0 as u32;
        // Every frame comes out in the call that sent it: no picture waits for a later one.
        for (setting, name, value) in [
            (CODECAPI_AVLowLatencyMode, "low_latency", VARIANT::from(true)),
            (CODECAPI_AVEncMPVDefaultBPictureCount, "b_pictures", VARIANT::from(0u32)),
            (CODECAPI_AVEncCommonRateControlMode, "rate_control", VARIANT::from(constant)),
            (CODECAPI_AVEncCommonMeanBitRate, "bit_rate", VARIANT::from(configuration.average_bit_rate)),
            (CODECAPI_AVEncMPVGOPSize, "key_frame_interval", VARIANT::from(configuration.maximum_key_frame_interval)),
        ] {
            // An encoder without one of them still encodes.
            if let Err(error) = set(&codec, &setting, &value) {
                LOG.debug(
                    "media_foundation_setting_refused",
                    &[("setting", LogValue::public(name)), ("cause", LogValue::error(&error))],
                );
            }
        }
        let mut engine = Self {
            transform,
            codec,
            frame_rate: u64::from(configuration.target_frame_rate),
            width,
            height,
            output_size: None,
            parameter_sets: Vec::new(),
            platform,
            _apartment: apartment,
        };
        engine.set_types(configuration).map_err(unavailable("SetType"))?;
        engine.read_output_type().map_err(unavailable("GetOutputStreamInfo"))?;
        for message in [MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, MFT_MESSAGE_NOTIFY_START_OF_STREAM] {
            // SAFETY: a message without a parameter, to a live encoder.
            unsafe { engine.transform.ProcessMessage(message, 0) }.map_err(unavailable("ProcessMessage"))?;
        }
        Ok(engine)
    }

    fn video_type(&self, format: &GUID) -> windows::core::Result<IMFMediaType> {
        let media_type = self.platform.media_type()?;
        let pair = |high: u64, low: u64| high << 32 | low;
        // SAFETY: attributes of a live media type; the keys and values live through each call.
        unsafe {
            media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
            media_type.SetGUID(&MF_MT_SUBTYPE, format)?;
            media_type.SetUINT64(&MF_MT_FRAME_RATE, pair(self.frame_rate, 1))?;
            media_type.SetUINT64(&MF_MT_FRAME_SIZE, pair(self.width as u64, self.height as u64))?;
            media_type.SetUINT64(&MF_MT_PIXEL_ASPECT_RATIO, pair(1, 1))?;
            media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
            media_type.SetUINT32(&MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709.0 as u32)?;
            media_type.SetUINT32(&MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709.0 as u32)?;
            media_type.SetUINT32(&MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709.0 as u32)?;
            media_type.SetUINT32(&MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235.0 as u32)?;
        }
        Ok(media_type)
    }

    /// The encoder takes its output type first.
    fn set_types(&self, configuration: &H264EncoderConfiguration) -> windows::core::Result<()> {
        let output = self.video_type(&MFVideoFormat_H264)?;
        let input = self.video_type(&MFVideoFormat_NV12)?;
        // SAFETY: live objects; the encoder keeps its own reference to each type.
        unsafe {
            output.SetUINT32(&MF_MT_AVG_BITRATE, configuration.average_bit_rate)?;
            output.SetUINT32(&MF_MT_MPEG2_PROFILE, eAVEncH264VProfile_Main.0 as u32)?;
            self.transform.SetOutputType(0, &output, 0)?;
            input.SetUINT32(&MF_MT_DEFAULT_STRIDE, self.width as u32)?;
            self.transform.SetInputType(0, &input, 0)
        }
    }

    fn read_output_type(&mut self) -> windows::core::Result<()> {
        // SAFETY: reads from live objects; the header's buffer has the size the encoder just said.
        unsafe {
            let output = self.transform.GetOutputCurrentType(0)?;
            // Absent until the encoder has them; key frames usually carry their own.
            if let Ok(size) = output.GetBlobSize(&MF_MT_MPEG_SEQUENCE_HEADER) {
                let mut header = vec![0; size as usize];
                output.GetBlob(&MF_MT_MPEG_SEQUENCE_HEADER, &mut header, None)?;
                self.parameter_sets = header;
            }
            let stream = self.transform.GetOutputStreamInfo(0)?;
            let own = MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES.0;
            let size = if stream.cbSize > 0 { stream.cbSize } else { self.picture_size() as u32 };
            self.output_size = (stream.dwFlags & own as u32 == 0).then_some(size);
        }
        Ok(())
    }

    fn picture_size(&self) -> usize {
        self.width * self.height * 3 / 2
    }

    fn input(&self, pixels: &Pixels, frame_index: u64) -> windows::core::Result<IMFSample> {
        let (width, height, size) = (self.width, self.height, self.picture_size());
        let (sample, buffer) = self.platform.sample(size as u32)?;
        let mut bytes = std::ptr::null_mut();
        // SAFETY: the buffer was made with `size` bytes, which are this function's alone while it is
        // locked and are written before they are lent as a slice.
        unsafe {
            buffer.Lock(&mut bytes, None, None)?;
            bytes.write_bytes(0, size);
            let (luma, chroma) = std::slice::from_raw_parts_mut(bytes, size).split_at_mut(width * height);
            let chroma = Chroma::Interleaved { plane: chroma, stride: width };
            convert(pixels.even_part(), &mut Planes { luma, luma_stride: width, chroma, width, height });
            buffer.Unlock()?;
            buffer.SetCurrentLength(size as u32)?;
            let time = frame_index.saturating_mul(UNITS_PER_SECOND) / self.frame_rate;
            sample.SetSampleTime(time.min(i64::MAX as u64) as i64)?;
            sample.SetSampleDuration((UNITS_PER_SECOND / self.frame_rate) as i64)?;
        }
        Ok(sample)
    }

    /// Takes every access unit the encoder has ready.
    fn drain(&mut self, output: &mut Vec<u8>) -> windows::core::Result<()> {
        loop {
            let sample = match self.output_size {
                Some(size) => Some(self.platform.sample(size)?.0),
                None => None,
            };
            let mut buffer = MFT_OUTPUT_DATA_BUFFER { pSample: ManuallyDrop::new(sample), ..Default::default() };
            let mut status = 0;
            // SAFETY: one buffer of one stream, alive through the call.
            let answer = unsafe { self.transform.ProcessOutput(0, std::slice::from_mut(&mut buffer), &mut status) };
            // Both are this function's to release, whoever made them.
            let sample = ManuallyDrop::into_inner(buffer.pSample);
            drop(ManuallyDrop::into_inner(buffer.pEvents));
            match answer {
                Ok(()) => {}
                Err(error) if error.code() == MF_E_TRANSFORM_NEED_MORE_INPUT => return Ok(()),
                Err(error) if error.code() == MF_E_TRANSFORM_STREAM_CHANGE => {
                    // SAFETY: live objects; the encoder offers the type it changed to.
                    unsafe {
                        let changed = self.transform.GetOutputAvailableType(0, 0)?;
                        self.transform.SetOutputType(0, &changed, 0)?;
                    }
                    self.read_output_type()?;
                    continue;
                }
                Err(error) => return Err(error),
            }
            let Some(sample) = sample else { continue };
            // SAFETY: a locked buffer has `length` readable bytes until it is unlocked.
            unsafe {
                let buffer = sample.ConvertToContiguousBuffer()?;
                let (mut bytes, mut length) = (std::ptr::null_mut(), 0);
                buffer.Lock(&mut bytes, None, Some(&mut length))?;
                output.extend_from_slice(std::slice::from_raw_parts(bytes, length as usize));
                buffer.Unlock()?;
            }
        }
    }

    fn encode_frame(
        &mut self,
        pixels: &Pixels,
        frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> windows::core::Result<()> {
        let sample = self.input(pixels, frame_index)?;
        if force_keyframe {
            set(&self.codec, &CODECAPI_AVEncVideoForceKeyFrame, &VARIANT::from(1u32))?;
        }
        // SAFETY: live objects; the encoder keeps its own reference to the sample.
        match unsafe { self.transform.ProcessInput(0, &sample, 0) } {
            // It still holds an earlier frame's output.
            Err(error) if error.code() == MF_E_NOTACCEPTING => {
                self.drain(output)?;
                // SAFETY: as above.
                unsafe { self.transform.ProcessInput(0, &sample, 0)? };
            }
            sent => sent?,
        }
        self.drain(output)
    }
}

impl Engine for MediaFoundationEngine {
    fn encode(
        &mut self,
        pixels: &Pixels,
        frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> TrailResult<()> {
        self.encode_frame(pixels, frame_index, force_keyframe, output).map_err(|error| {
            encoder_failure("Media Foundation failed to encode a frame.").detail("cause", error.to_string())
        })?;
        if has_unit(output, IDR_PICTURE) && !has_unit(output, SEQUENCE_PARAMETER_SET) {
            output.splice(0..0, self.parameter_sets.iter().copied());
        }
        Ok(())
    }

    fn change_bit_rate(&mut self, average_bit_rate: u32) -> TrailResult<()> {
        set(&self.codec, &CODECAPI_AVEncCommonMeanBitRate, &VARIANT::from(average_bit_rate)).map_err(|error| {
            encoder_failure("Media Foundation rejected a bit rate.").detail("cause", error.to_string())
        })
    }
}

fn set(codec: &ICodecAPI, setting: &GUID, value: &VARIANT) -> windows::core::Result<()> {
    // SAFETY: a live encoder reads the setting and its value during the call.
    unsafe { codec.SetValue(setting, value) }
}

/// Whether an Annex B stream has a unit of this type.
fn has_unit(stream: &[u8], unit_type: u8) -> bool {
    stream.windows(4).any(|bytes| bytes[..3] == [0, 0, 1] && bytes[3] & 0x1F == unit_type)
}

fn unavailable(operation: &'static str) -> impl Fn(Error) -> TrailError {
    move |error| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "Media Foundation cannot encode H.264 here.")
            .detail("operation", operation)
            .detail("cause", error.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_unit_is_found_by_its_type_after_either_start_code() {
        let stream = [0, 0, 0, 1, 0x67, 9, 0, 0, 1, 0x65, 9];
        assert!(has_unit(&stream, SEQUENCE_PARAMETER_SET) && has_unit(&stream, IDR_PICTURE));
        assert!(!has_unit(&stream, 8) && !has_unit(&[0, 0, 1], 0));
    }
}
