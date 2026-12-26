//! An audio queue that plays 48 kHz stereo signed 16-bit PCM on one of the Mac's outputs.

use std::ffi::c_void;
use std::ptr::NonNull;

use block2::RcBlock;
use dispatch2::DispatchQueue;
use objc2_audio_toolbox::{
    AudioQueueAllocateBuffer, AudioQueueBufferRef, AudioQueueDispose, AudioQueueEnqueueBuffer, AudioQueueFreeBuffer,
    AudioQueueNewOutputWithDispatchQueue, AudioQueueRef, AudioQueueSetProperty, AudioQueueStart, AudioQueueStop,
    kAudioQueueProperty_CurrentDevice,
};
use objc2_core_audio_types::{
    AudioStreamBasicDescription, kAudioFormatFlagIsPacked, kAudioFormatFlagIsSignedInteger, kAudioFormatLinearPCM,
};
use objc2_core_foundation::CFString;
use trail_logging::LogValue;

use super::{BAD_DEVICE_STATUS, BAD_SIZE_STATUS, check};
use crate::LOG;

/// Disposed of when dropped, which stops it at once.
pub(crate) struct SoundQueue {
    queue: AudioQueueRef,
}

// SAFETY: Audio Queue Services may be called from any thread, and the owner uses it from one serial
// queue.
unsafe impl Send for SoundQueue {}

impl SoundQueue {
    /// Opens `output`, a Core Audio device UID, or the Mac's current output. `played` hears, on
    /// `reports`, the size of each buffer the Mac finished with. Errors are Core Audio status codes.
    pub(crate) fn open(
        output: Option<&str>,
        reports: &DispatchQueue,
        played: impl Fn(usize) + Send + Sync + 'static,
    ) -> Result<Self, i32> {
        let mut format = AudioStreamBasicDescription {
            mSampleRate: 48_000.0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 16,
            mReserved: 0,
        };
        let finished: RcBlock<dyn Fn(AudioQueueRef, AudioQueueBufferRef)> =
            RcBlock::new(move |queue: AudioQueueRef, buffer: AudioQueueBufferRef| {
                // SAFETY: the queue lends the buffer it finished with, which it does not use again.
                let size = unsafe { (*buffer).mAudioDataByteSize } as usize;
                free(queue, buffer);
                played(size);
            });
        let mut queue: AudioQueueRef = std::ptr::null_mut();
        // SAFETY: the out pointer and the format live through the call; the queue copies the block
        // and retains the dispatch queue.
        let status = unsafe {
            AudioQueueNewOutputWithDispatchQueue(
                NonNull::from(&mut queue),
                NonNull::from(&mut format),
                0,
                reports,
                RcBlock::as_ptr(&finished),
            )
        };
        check(status)?;
        if queue.is_null() {
            return Err(BAD_DEVICE_STATUS);
        }
        let opened = Self { queue };
        if let Some(uid) = output {
            let uid = CFString::from_str(uid);
            let mut pointer: *const CFString = &*uid;
            // SAFETY: the property is one CFString reference, alive through the call.
            let status = unsafe {
                AudioQueueSetProperty(
                    opened.queue,
                    kAudioQueueProperty_CurrentDevice,
                    NonNull::from(&mut pointer).cast::<c_void>(),
                    size_of::<*const CFString>() as u32,
                )
            };
            check(status)?;
        }
        Ok(opened)
    }

    /// Hands `pcm` to the Mac to play after what it already has.
    pub(crate) fn enqueue(&self, pcm: &[u8]) -> Result<(), i32> {
        let size = u32::try_from(pcm.len()).map_err(|_| BAD_SIZE_STATUS)?;
        let mut buffer: AudioQueueBufferRef = std::ptr::null_mut();
        // SAFETY: the queue is live and the out pointer lives through the call.
        check(unsafe { AudioQueueAllocateBuffer(self.queue, size, NonNull::from(&mut buffer)) })?;
        if buffer.is_null() {
            return Err(BAD_SIZE_STATUS);
        }
        // SAFETY: the buffer was allocated with room for `size` bytes and nobody else has it yet.
        unsafe {
            (*buffer).mAudioData.cast::<u8>().copy_from_nonoverlapping(NonNull::from(pcm).cast::<u8>(), pcm.len());
            (*buffer).mAudioDataByteSize = size;
        }
        // SAFETY: the buffer is this queue's; linear PCM has no packet descriptions.
        let status = unsafe { AudioQueueEnqueueBuffer(self.queue, buffer, 0, std::ptr::null()) };
        if status != 0 {
            free(self.queue, buffer);
        }
        check(status)
    }

    pub(crate) fn start(&self) -> Result<(), i32> {
        // SAFETY: the queue is live; no start time means as soon as possible.
        check(unsafe { AudioQueueStart(self.queue, std::ptr::null()) })
    }

    pub(crate) fn stop(&self) {
        // SAFETY: the queue is live.
        let status = unsafe { AudioQueueStop(self.queue, true) };
        if status != 0 {
            LOG.debug("Could not stop an audio queue", &[("status", LogValue::public(status))]);
        }
    }
}

fn free(queue: AudioQueueRef, buffer: AudioQueueBufferRef) {
    // SAFETY: the buffer belongs to the queue and is not enqueued.
    let status = unsafe { AudioQueueFreeBuffer(queue, buffer) };
    if status != 0 {
        LOG.debug("Could not free an audio buffer", &[("status", LogValue::public(status))]);
    }
}

impl Drop for SoundQueue {
    fn drop(&mut self) {
        // SAFETY: the queue is live and nothing uses it afterwards.
        let status = unsafe { AudioQueueDispose(self.queue, true) };
        if status != 0 {
            LOG.debug("Could not dispose of an audio queue", &[("status", LogValue::public(status))]);
        }
    }
}
