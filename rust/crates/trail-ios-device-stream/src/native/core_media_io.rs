//! CoreMediaIO's C interface, which is the only way macOS offers an iPhone's screen over USB, and
//! the sample buffers it queues.

use std::ffi::c_void;
use std::ptr::{self, NonNull};
use std::sync::Arc;

use block2::RcBlock;
use dispatch2::{DispatchQueue, DispatchRetained};
use objc2_core_audio_types::{
    kAudioFormatFlagIsBigEndian, kAudioFormatFlagIsFloat, kAudioFormatFlagIsNonInterleaved,
    kAudioFormatFlagIsSignedInteger, kAudioFormatLinearPCM,
};
use objc2_core_foundation::{CFArray, CFBoolean, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMAudioFormatDescriptionGetStreamBasicDescription, CMSampleBuffer, CMTimeFlags, CMTimeRoundingMethod,
    CMVideoFormatDescriptionGetDimensions, kCMMediaType_Audio, kCMMediaType_Video, kCMSampleAttachmentKey_NotSync,
    kCMVideoCodecType_H264, kCMVideoCodecType_HEVC,
};
use trail_ios_device_contracts::IosDeviceStreamEvent;
use trail_ios_toolchain::native::pooled;
use trail_logging::{Area, LogValue, Logger};
use trail_stream::ScreenStreamCodec;

use super::IosDeviceCmioCallbackTarget;
use super::hevc_format::configuration_atom;

static LOG: Logger = Logger::new(Area::Ios, "device-cmio-stream");

pub(crate) type CmioObjectId = u32;

const SYSTEM_OBJECT: CmioObjectId = 1;

const fn code(text: &[u8; 4]) -> u32 {
    u32::from_be_bytes(*text)
}

const PROPERTY_DEVICES: u32 = code(b"dev#");
const PROPERTY_ALLOW_SCREEN_CAPTURE_DEVICES: u32 = code(b"yes ");
const PROPERTY_DEVICE_IS_ALIVE: u32 = code(b"livn");
const PROPERTY_STREAMS: u32 = code(b"stm#");
pub(crate) const PROPERTY_MODEL_UID: u32 = code(b"muid");
pub(crate) const PROPERTY_DEVICE_UID: u32 = code(b"uid ");
pub(crate) const PROPERTY_NAME: u32 = code(b"lnam");
const SCOPE_GLOBAL: u32 = code(b"glob");
const SCOPE_INPUT: u32 = code(b"inpt");
const ELEMENT_MAIN: u32 = 0;

#[repr(C)]
struct Address {
    selector: u32,
    scope: u32,
    element: u32,
}

impl Address {
    fn global(selector: u32) -> Self {
        Self { selector, scope: SCOPE_GLOBAL, element: ELEMENT_MAIN }
    }
}

type QueueAltered = unsafe extern "C" fn(CmioObjectId, *mut c_void, *mut c_void);
type Listener = block2::DynBlock<dyn Fn(u32, *const c_void)>;

#[link(name = "CoreMediaIO", kind = "framework")]
unsafe extern "C" {
    fn CMIOObjectHasProperty(object: CmioObjectId, address: *const Address) -> u8;
    fn CMIOObjectGetPropertyDataSize(
        object: CmioObjectId,
        address: *const Address,
        qualifier_size: u32,
        qualifier: *const c_void,
        size: *mut u32,
    ) -> i32;
    fn CMIOObjectGetPropertyData(
        object: CmioObjectId,
        address: *const Address,
        qualifier_size: u32,
        qualifier: *const c_void,
        size: u32,
        used: *mut u32,
        data: *mut c_void,
    ) -> i32;
    fn CMIOObjectSetPropertyData(
        object: CmioObjectId,
        address: *const Address,
        qualifier_size: u32,
        qualifier: *const c_void,
        size: u32,
        data: *const c_void,
    ) -> i32;
    fn CMIOObjectAddPropertyListenerBlock(
        object: CmioObjectId,
        address: *const Address,
        queue: *const DispatchQueue,
        listener: *const Listener,
    ) -> i32;
    fn CMIOObjectRemovePropertyListenerBlock(
        object: CmioObjectId,
        address: *const Address,
        queue: *const DispatchQueue,
        listener: *const Listener,
    ) -> i32;
    fn CMIOStreamCopyBufferQueue(
        stream: CmioObjectId,
        altered: QueueAltered,
        refcon: *mut c_void,
        queue: *mut *mut CFType,
    ) -> i32;
    fn CMIODeviceStartStream(device: CmioObjectId, stream: CmioObjectId) -> i32;
    fn CMIODeviceStopStream(device: CmioObjectId, stream: CmioObjectId) -> i32;
}

#[link(name = "CoreMedia", kind = "framework")]
unsafe extern "C" {
    fn CMSimpleQueueDequeue(queue: *const CFType) -> *const c_void;
}

/// Lets CoreMediaIO publish the screens of connected iOS devices to this process.
pub(crate) fn allow_screen_capture_devices() -> i32 {
    let address = Address::global(PROPERTY_ALLOW_SCREEN_CAPTURE_DEVICES);
    let allow: u32 = 1;
    pooled(|| {
        // SAFETY: the address and the value are live locals of the size given.
        unsafe {
            CMIOObjectSetPropertyData(
                SYSTEM_OBJECT,
                &address,
                0,
                ptr::null(),
                size_of::<u32>() as u32,
                (&raw const allow).cast(),
            )
        }
    })
}

/// The 32-bit object ids a list property holds; `None` when it could not be read.
fn object_list(object: CmioObjectId, address: &Address) -> Option<Vec<CmioObjectId>> {
    pooled(|| {
        let mut size = 0;
        // SAFETY: the address and the out size are live.
        let status = unsafe { CMIOObjectGetPropertyDataSize(object, address, 0, ptr::null(), &mut size) };
        if status != 0 || size == 0 {
            return None;
        }
        let mut objects: Vec<CmioObjectId> = vec![0; size as usize / size_of::<CmioObjectId>()];
        let capacity = (objects.len() * size_of::<CmioObjectId>()) as u32;
        let mut used = 0;
        // SAFETY: the buffer holds `capacity` bytes and the call writes no more than that.
        let status = unsafe {
            CMIOObjectGetPropertyData(object, address, 0, ptr::null(), capacity, &mut used, objects.as_mut_ptr().cast())
        };
        if status != 0 {
            return None;
        }
        objects.truncate(used as usize / size_of::<CmioObjectId>());
        Some(objects)
    })
}

pub(crate) fn device_ids() -> Vec<CmioObjectId> {
    object_list(SYSTEM_OBJECT, &Address::global(PROPERTY_DEVICES)).unwrap_or_default()
}

/// The device's input streams; `None` when the list could not be read.
pub(crate) fn input_stream_ids(device: CmioObjectId) -> Option<Vec<CmioObjectId>> {
    object_list(device, &Address { selector: PROPERTY_STREAMS, scope: SCOPE_INPUT, element: ELEMENT_MAIN })
}

pub(crate) fn string_property(object: CmioObjectId, selector: u32) -> Option<String> {
    let address = Address::global(selector);
    pooled(|| {
        // SAFETY: the address is a live local.
        if unsafe { CMIOObjectHasProperty(object, &address) } == 0 {
            return None;
        }
        let mut size = 0;
        // SAFETY: the address and the out size are live.
        let status = unsafe { CMIOObjectGetPropertyDataSize(object, &address, 0, ptr::null(), &mut size) };
        if status != 0 || size as usize != size_of::<*const CFString>() {
            return None;
        }
        let mut value: *mut CFString = ptr::null_mut();
        let mut used = 0;
        // SAFETY: the property is one string reference, which `value` has room for.
        let status = unsafe {
            CMIOObjectGetPropertyData(object, &address, 0, ptr::null(), size, &mut used, (&raw mut value).cast())
        };
        let value = NonNull::new(value).filter(|_| status == 0)?;
        // SAFETY: the caller of a CoreMediaIO string property owns one reference.
        let value = unsafe { CFRetained::from_raw(value) };
        Some(value.to_string())
    })
}

pub(crate) fn device_is_alive(device: CmioObjectId) -> bool {
    let address = Address::global(PROPERTY_DEVICE_IS_ALIVE);
    let mut alive: u32 = 0;
    let mut used = 0;
    // SAFETY: the address and both out values are live locals of the sizes given.
    let status = unsafe {
        CMIOObjectGetPropertyData(
            device,
            &address,
            0,
            ptr::null(),
            size_of::<u32>() as u32,
            &mut used,
            (&raw mut alive).cast(),
        )
    };
    status == 0 && alive != 0
}

pub(crate) fn start_stream(device: CmioObjectId, stream: CmioObjectId) -> i32 {
    // SAFETY: two object ids; CoreMediaIO answers with a status for ids it does not know.
    pooled(|| unsafe { CMIODeviceStartStream(device, stream) })
}

pub(crate) fn stop_stream(device: CmioObjectId, stream: CmioObjectId) -> i32 {
    // SAFETY: as for the start.
    pooled(|| unsafe { CMIODeviceStopStream(device, stream) })
}

unsafe extern "C" fn queue_altered(_: CmioObjectId, _: *mut c_void, refcon: *mut c_void) {
    // SAFETY: the refcon is the target the queue's owner keeps retained.
    if let Some(target) = unsafe { refcon.cast::<IosDeviceCmioCallbackTarget>().as_ref() } {
        target.signal();
    }
}

/// A stream's buffer queue and the reference its callback holds on the target.
pub(crate) struct CmioBufferQueue {
    queue: CFRetained<CFType>,
    refcon: *const IosDeviceCmioCallbackTarget,
}

// SAFETY: a CMSimpleQueue is a lock-free single-reader queue that may be read from any thread (its
// owner reads it from one serial queue), and the target is `Send + Sync`.
unsafe impl Send for CmioBufferQueue {}
// SAFETY: as above.
unsafe impl Sync for CmioBufferQueue {}

impl CmioBufferQueue {
    /// `Err` is the status CoreMediaIO refused the queue with.
    pub(crate) fn copy(stream: CmioObjectId, target: &Arc<IosDeviceCmioCallbackTarget>) -> Result<Self, i32> {
        let refcon = Arc::into_raw(target.clone());
        let mut queue: *mut CFType = ptr::null_mut();
        // SAFETY: the callback has the declared signature, the refcon stays retained for as long as
        // the queue's owner lives and the out pointer is a live local.
        let status = pooled(|| unsafe {
            CMIOStreamCopyBufferQueue(stream, queue_altered, refcon.cast_mut().cast(), &mut queue)
        });
        match NonNull::new(queue) {
            // SAFETY: a successful copy hands over one reference.
            Some(queue) if status == 0 => Ok(Self { queue: unsafe { CFRetained::from_raw(queue) }, refcon }),
            _ => {
                // SAFETY: the reference made above, which no queue keeps.
                drop(unsafe { Arc::from_raw(refcon) });
                Err(status)
            }
        }
    }

    /// The oldest queued sample. Only one thread may call this at a time.
    pub(crate) fn dequeue(&self) -> Option<CmioSample> {
        // SAFETY: the queue is alive.
        let raw = unsafe { CMSimpleQueueDequeue(&*self.queue) };
        let sample = NonNull::new(raw.cast_mut())?.cast::<CMSampleBuffer>();
        // SAFETY: each queued element is a sample buffer whose reference passes to the reader.
        Some(CmioSample(unsafe { CFRetained::from_raw(sample) }))
    }
}

impl Drop for CmioBufferQueue {
    fn drop(&mut self) {
        // SAFETY: the reference made in `copy`, released once.
        drop(unsafe { Arc::from_raw(self.refcon) });
    }
}

/// Calls its handler when the device's liveness changes, for as long as it lives.
pub(crate) struct CmioAliveListener {
    device: CmioObjectId,
    queue: DispatchRetained<DispatchQueue>,
    block: RcBlock<dyn Fn(u32, *const c_void)>,
}

// SAFETY: the block only captures a `Send + Sync` handler and is run on the dispatch queue; adding
// and removing a listener may be done from any thread.
unsafe impl Send for CmioAliveListener {}
// SAFETY: as above.
unsafe impl Sync for CmioAliveListener {}

impl CmioAliveListener {
    pub(crate) fn add(
        device: CmioObjectId,
        queue: DispatchRetained<DispatchQueue>,
        handler: impl Fn() + Send + Sync + 'static,
    ) -> Result<Self, i32> {
        let block: RcBlock<dyn Fn(u32, *const c_void)> = RcBlock::new(move |_: u32, _: *const c_void| handler());
        let address = Address::global(PROPERTY_DEVICE_IS_ALIVE);
        // SAFETY: the address, queue and block are alive; CoreMediaIO keeps what it needs.
        let status = pooled(|| unsafe {
            CMIOObjectAddPropertyListenerBlock(device, &address, &*queue, RcBlock::as_ptr(&block))
        });
        if status == 0 { Ok(Self { device, queue, block }) } else { Err(status) }
    }
}

impl Drop for CmioAliveListener {
    fn drop(&mut self) {
        let address = Address::global(PROPERTY_DEVICE_IS_ALIVE);
        // SAFETY: the same object, address, queue and block the listener was added with.
        let status = pooled(|| unsafe {
            CMIOObjectRemovePropertyListenerBlock(self.device, &address, &*self.queue, RcBlock::as_ptr(&self.block))
        });
        if status != 0 {
            LOG.debug("CMIO alive listener could not be removed", &[("status", LogValue::public(status))]);
        }
    }
}

/// What one video sample buffer carries.
pub(crate) struct CmioPicture {
    pub codec: ScreenStreamCodec,
    pub width: i64,
    pub height: i64,
    /// The `avcC` or `hvcC` record.
    pub configuration: Option<Vec<u8>>,
    /// `None` when the sample carries no bytes.
    pub payload: Option<Vec<u8>>,
    pub is_sync: bool,
    /// The presentation time, when it is a usable one.
    pub seconds: Option<f64>,
}

pub(crate) struct CmioSample(CFRetained<CMSampleBuffer>);

impl CmioSample {
    /// The USB stream carries pictures and sound in separate sample buffers. Never interpret
    /// an unfamiliar layout as the signed interleaved PCM expected by the host player.
    pub(crate) fn sound(&self) -> Option<IosDeviceStreamEvent> {
        pooled(|| {
            let sample = &self.0;
            // SAFETY: the sample owns a live description. Only an audio description is read as audio.
            let format = unsafe { sample.format_description() }?;
            if unsafe { format.media_type() } != kCMMediaType_Audio {
                return None;
            }
            let rejected = || IosDeviceStreamEvent::Issue("Invalid USB audio format, payload or timestamp".into());
            // SAFETY: the audio description remains alive throughout the read.
            let Some(audio) = (unsafe { CMAudioFormatDescriptionGetStreamBasicDescription(&format).as_ref() }) else {
                return Some(rejected());
            };
            let incompatible = kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved;
            if audio.mFormatID != kAudioFormatLinearPCM
                || audio.mSampleRate != 48_000.0
                || audio.mChannelsPerFrame != 2
                || audio.mBitsPerChannel != 16
                || audio.mBytesPerFrame != 4
                || audio.mFormatFlags & (incompatible | kAudioFormatFlagIsSignedInteger)
                    != kAudioFormatFlagIsSignedInteger
            {
                return Some(rejected());
            }
            // SAFETY: reads of the retained sample and a conversion between time scales.
            let (time, frames) = unsafe {
                (
                    sample
                        .presentation_time_stamp()
                        .convert_scale(1_000_000_000, CMTimeRoundingMethod::RoundHalfAwayFromZero),
                    sample.num_samples(),
                )
            };
            let flags = time.flags;
            if !flags.contains(CMTimeFlags::Valid)
                || flags
                    .intersects(CMTimeFlags::PositiveInfinity | CMTimeFlags::NegativeInfinity | CMTimeFlags::Indefinite)
                || time.value < 0
                || time.epoch != 0
            {
                return Some(rejected());
            }
            let Some(data) = payload(sample) else { return Some(rejected()) };
            if usize::try_from(frames).ok().and_then(|n| n.checked_mul(4)) != Some(data.len()) {
                return Some(rejected());
            }
            Some(IosDeviceStreamEvent::Pcm { data: data.into(), host_nanoseconds: time.value as u64 })
        })
    }

    /// `None` for anything that is not an H.264 or HEVC picture with a size.
    pub(crate) fn picture(&self) -> Option<CmioPicture> {
        pooled(|| {
            let sample = &self.0;
            // SAFETY: the sample buffer is alive.
            let format = unsafe { sample.format_description() }?;
            // SAFETY: the description is alive.
            let (media, sub_type) = unsafe { (format.media_type(), format.media_sub_type()) };
            if media != kCMMediaType_Video {
                return None;
            }
            let (codec, atom) = if sub_type == kCMVideoCodecType_H264 {
                (ScreenStreamCodec::H264, "avcC")
            } else if sub_type == kCMVideoCodecType_HEVC {
                (ScreenStreamCodec::Hevc, "hvcC")
            } else {
                return None;
            };
            // SAFETY: the description is alive and is a video description.
            let dimensions = unsafe { CMVideoFormatDescriptionGetDimensions(&format) };
            if dimensions.width <= 0 || dimensions.height <= 0 {
                return None;
            }
            // SAFETY: the sample buffer is alive.
            let time = unsafe { sample.presentation_time_stamp() };
            let flags = time.flags;
            // SAFETY: a plain value conversion.
            let seconds = flags.contains(CMTimeFlags::Valid).then(|| unsafe { time.seconds() });
            Some(CmioPicture {
                codec,
                width: dimensions.width.into(),
                height: dimensions.height.into(),
                configuration: configuration_atom(&format, atom),
                payload: payload(sample),
                is_sync: is_sync(sample),
                seconds: seconds.filter(|seconds| seconds.is_finite() && *seconds >= 0.0),
            })
        })
    }
}

fn payload(sample: &CMSampleBuffer) -> Option<Vec<u8>> {
    // SAFETY: the sample buffer is alive.
    let block = unsafe { sample.data_buffer() }?;
    // SAFETY: the block buffer is alive.
    let length = unsafe { block.data_length() };
    if length == 0 {
        return None;
    }
    let mut bytes = vec![0; length];
    let destination = NonNull::from(bytes.as_mut_slice()).cast();
    // SAFETY: the destination holds exactly the number of bytes asked for.
    let status = unsafe { block.copy_data_bytes(0, length, destination) };
    (status == 0).then_some(bytes)
}

fn is_sync(sample: &CMSampleBuffer) -> bool {
    // SAFETY: the sample buffer is alive and nothing is created.
    let Some(attachments) = (unsafe { sample.sample_attachments_array(false) }) else { return true };
    // SAFETY: CoreMedia documents this array as one dictionary with string keys per sample.
    let attachments = unsafe { CFRetained::cast_unchecked::<CFArray<CFDictionary<CFString, CFType>>>(attachments) };
    // SAFETY: a constant string the framework exports for the life of the process.
    let key = unsafe { kCMSampleAttachmentKey_NotSync };
    let not_sync = attachments
        .get(0)
        .and_then(|first| first.get(key))
        .is_some_and(|value| value.downcast_ref::<CFBoolean>().is_some_and(CFBoolean::as_bool));
    !not_sync
}

#[cfg(test)]
mod tests {
    use super::*;
    use objc2_core_audio_types::{AudioStreamBasicDescription, kAudioFormatFlagIsPacked};
    use objc2_core_media::{
        CMAudioFormatDescriptionCreate, CMAudioSampleBufferCreateReadyWithPacketDescriptions, CMBlockBuffer, CMTime,
        kCMBlockBufferAssureMemoryNowFlag,
    };

    const STEREO: [u8; 8] = [0, 64, 0, 192, 0, 0, 255, 127];

    fn audio_sample(ticks: i64, rate: f64) -> CmioSample {
        let mut description = AudioStreamBasicDescription {
            mSampleRate: rate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0,
        };
        // SAFETY: each call writes to a live local. Each successful create returns one owned
        // reference. The block owns exactly two stereo frames, initialized before use.
        unsafe {
            let mut format = ptr::null();
            assert_eq!(
                CMAudioFormatDescriptionCreate(
                    None,
                    NonNull::from(&mut description),
                    0,
                    ptr::null(),
                    0,
                    ptr::null(),
                    None,
                    NonNull::from(&mut format),
                ),
                0
            );
            let format = CFRetained::from_raw(NonNull::new(format.cast_mut()).unwrap());
            let mut block = ptr::null_mut();
            assert_eq!(
                CMBlockBuffer::create_with_memory_block(
                    None,
                    ptr::null_mut(),
                    STEREO.len(),
                    None,
                    ptr::null(),
                    0,
                    STEREO.len(),
                    kCMBlockBufferAssureMemoryNowFlag,
                    NonNull::from(&mut block),
                ),
                0
            );
            let block = CFRetained::from_raw(NonNull::new(block).unwrap());
            assert_eq!(CMBlockBuffer::replace_data_bytes(NonNull::from(&STEREO).cast(), &block, 0, STEREO.len(),), 0);
            let mut sample = ptr::null_mut();
            assert_eq!(
                CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                    None,
                    &block,
                    &format,
                    2,
                    CMTime::new(ticks, 48_000),
                    ptr::null(),
                    NonNull::from(&mut sample),
                ),
                0
            );
            CmioSample(CFRetained::from_raw(NonNull::new(sample).unwrap()))
        }
    }

    #[test]
    fn cmio_stereo_keeps_its_first_samples_host_time_without_rtp_wrap() {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/109
        let sample = audio_sample(4_800_000_001, 48_000.0);
        assert!(sample.picture().is_none());
        assert_eq!(
            sample.sound(),
            Some(IosDeviceStreamEvent::Pcm {
                data: bytes::Bytes::from_static(&STEREO),
                host_nanoseconds: 100_000_000_020_833,
            })
        );
    }

    #[test]
    fn cmio_rejects_negative_times_and_unsuitable_pcm() {
        for sample in [audio_sample(-1, 48_000.0), audio_sample(0, 44_100.0)] {
            assert!(matches!(sample.sound(), Some(IosDeviceStreamEvent::Issue(_))));
        }
    }
}
