//! An IO proc that only writes a device's output.

use std::ffi::c_void;
use std::mem::{offset_of, size_of};
use std::ptr::NonNull;

use block2::RcBlock;
use objc2_core_audio::{
    AudioDeviceCreateIOProcIDWithBlock, AudioDeviceDestroyIOProcID, AudioDeviceIOProcID, AudioDeviceStart,
    AudioDeviceStop, AudioHardwareIOProcStreamUsage, AudioObjectGetPropertyData, AudioObjectSetPropertyData,
    kAudioDevicePropertyIOProcStreamUsage, kAudioDevicePropertyStreams,
};
use objc2_core_audio_types::{AudioBuffer, AudioBufferList, AudioTimeStamp};

use super::{BAD_SIZE_STATUS, check, input_address, property_size};

/// The output buffers of one IO cycle: 32-bit float, interleaved.
pub(crate) struct OutputBuffers<'a> {
    buffers: &'a [AudioBuffer],
}

impl OutputBuffers<'_> {
    pub(crate) fn len(&self) -> usize {
        self.buffers.len()
    }

    /// The frames and channels of buffer `index`; none when it has no memory.
    pub(crate) fn shape(&self, index: usize) -> Option<(usize, usize)> {
        let buffer = self.buffers.get(index).filter(|buffer| !buffer.mData.is_null())?;
        let channels = buffer.mNumberChannels.max(1) as usize;
        Some((buffer.mDataByteSize as usize / (size_of::<f32>() * channels), channels))
    }

    pub(crate) fn samples(&mut self, index: usize) -> Option<&mut [f32]> {
        let (frames, channels) = self.shape(index)?;
        // SAFETY: Core Audio gives each output buffer `mDataByteSize` writable bytes of floats for
        // this cycle, and `&mut self` keeps one slice of them at a time.
        Some(unsafe { std::slice::from_raw_parts_mut(self.buffers[index].mData.cast::<f32>(), frames * channels) })
    }

    pub(crate) fn sample(&mut self, index: usize, at: usize) -> Option<f32> {
        self.samples(index)?.get(at).copied()
    }
}

type IoBlock = dyn Fn(
    NonNull<AudioTimeStamp>,
    NonNull<AudioBufferList>,
    NonNull<AudioTimeStamp>,
    NonNull<AudioBufferList>,
    NonNull<AudioTimeStamp>,
);

/// A started IO proc. The HAL keeps `render` alive until the proc is destroyed.
pub(crate) struct PlaybackProc {
    device: u32,
    proc: AudioDeviceIOProcID,
}

impl PlaybackProc {
    /// Errors are Core Audio status codes. `render` runs on the real-time thread.
    pub(crate) fn start(
        device: u32,
        render: impl Fn(&mut OutputBuffers<'_>) + Send + Sync + 'static,
    ) -> Result<Self, i32> {
        let block: RcBlock<IoBlock> = RcBlock::new(
            move |_now: NonNull<AudioTimeStamp>,
                  _input: NonNull<AudioBufferList>,
                  _input_time: NonNull<AudioTimeStamp>,
                  output: NonNull<AudioBufferList>,
                  _output_time: NonNull<AudioTimeStamp>| {
                // SAFETY: the list has `mNumberBuffers` buffers after its header, valid for this
                // cycle.
                let buffers = unsafe {
                    let list = output.as_ptr();
                    std::slice::from_raw_parts(
                        (&raw const (*list).mBuffers).cast::<AudioBuffer>(),
                        (*list).mNumberBuffers as usize,
                    )
                };
                render(&mut OutputBuffers { buffers });
            },
        );
        let mut proc: AudioDeviceIOProcID = None;
        // SAFETY: the out pointer lives through the call and the HAL copies the block.
        let status = unsafe {
            AudioDeviceCreateIOProcIDWithBlock(NonNull::from(&mut proc), device, None, RcBlock::as_ptr(&block))
        };
        check(status)?;
        let Some(pointer) = proc else { return Err(super::BAD_DEVICE_STATUS) };
        let started = disable_input(device, pointer as *mut c_void).and_then(|()| {
            // SAFETY: the proc was just created on this device.
            check(unsafe { AudioDeviceStart(device, proc) })
        });
        let running = Self { device, proc };
        match started {
            Ok(()) => Ok(running),
            Err(status) => {
                // SAFETY: the proc was created on this device and is destroyed once.
                let destroyed = unsafe { AudioDeviceDestroyIOProcID(running.device, running.proc) };
                if destroyed != 0 {
                    crate::LOG.debug(
                        "Could not destroy a playback proc that did not start",
                        &[("status", trail_logging::LogValue::public(destroyed))],
                    );
                }
                Err(status)
            }
        }
    }

    /// The statuses of stopping and destroying the proc.
    pub(crate) fn stop(self) -> (i32, i32) {
        // SAFETY: the proc was created on this device, and `self` is consumed, so it is stopped
        // and destroyed once.
        unsafe { (AudioDeviceStop(self.device, self.proc), AudioDeviceDestroyIOProcID(self.device, self.proc)) }
    }
}

/// Turns off every input stream for this IO proc, so starting it reads no input.
fn disable_input(device: u32, proc: *mut c_void) -> Result<(), i32> {
    let mut address = input_address(kAudioDevicePropertyIOProcStreamUsage);
    // The feed has no input stream: nothing to turn off.
    if !property_size(device, input_address(kAudioDevicePropertyStreams)).is_ok_and(|size| size > 0) {
        return Ok(());
    }
    let mut size = property_size(device, address)?;
    let header = offset_of!(AudioHardwareIOProcStreamUsage, mStreamIsOn);
    if (size as usize) < header {
        return Err(BAD_SIZE_STATUS);
    }
    let bytes = (size as usize).max(size_of::<AudioHardwareIOProcStreamUsage>());
    // Words of eight bytes give the structure its alignment.
    let mut buffer = vec![0_u64; bytes.div_ceil(size_of::<u64>())];
    let data = buffer.as_mut_ptr().cast::<u8>();
    // SAFETY: the structure starts with the proc's pointer, and the buffer is at least its size.
    unsafe { data.cast::<*mut c_void>().write(proc) };
    let Some(pointer) = NonNull::new(data.cast::<c_void>()) else { return Err(BAD_SIZE_STATUS) };
    // SAFETY: the buffer is at least `size` bytes and lives through the call.
    check(unsafe {
        AudioObjectGetPropertyData(
            device,
            NonNull::from(&mut address),
            0,
            std::ptr::null(),
            NonNull::from(&mut size),
            pointer,
        )
    })?;
    // SAFETY: `mNumberStreams` follows the pointer, inside the buffer.
    let streams =
        unsafe { data.add(offset_of!(AudioHardwareIOProcStreamUsage, mNumberStreams)).cast::<u32>().read() } as usize;
    if header + streams * size_of::<u32>() > size as usize {
        return Err(BAD_SIZE_STATUS);
    }
    // SAFETY: the `streams` flags fit in the `size` bytes, checked above.
    unsafe { std::slice::from_raw_parts_mut(data.add(header).cast::<u32>(), streams) }.fill(0);
    // SAFETY: the buffer is `size` bytes long and lives through the call.
    check(unsafe {
        AudioObjectSetPropertyData(device, NonNull::from(&mut address), 0, std::ptr::null(), size, pointer)
    })
}
