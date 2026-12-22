//! The screen stream of a generation and the device's sound beside it.

use std::ffi::c_void;
use std::sync::Arc;

use trail_idevice as library;
use trail_idevice::{TrailIDeviceAudio, TrailIDeviceStream};

use super::{Context, Guarded, NativeGeneration, c_text, copy_bytes, end_on_thread, take_string};

/// Kind, bytes, flags and RTP timestamp, on the generation thread.
pub(crate) type StreamHandler = Box<dyn Fn(i32, Vec<u8>, u32, u32) + Send + Sync>;
/// Kind, bytes, flags, RTP timestamp and host nanoseconds, on the generation thread.
pub(crate) type AudioHandler = Box<dyn Fn(i32, Vec<u8>, u32, u32, u64) + Send + Sync>;

unsafe extern "C" fn stream_event(
    context: *mut c_void,
    kind: i32,
    data: *const u8,
    length: usize,
    flags: u32,
    timestamp: u32,
) {
    if context.is_null() {
        return;
    }
    // SAFETY: the context is the handler boxed at open, alive until close returned.
    let handler = unsafe { &*context.cast::<StreamHandler>() };
    // SAFETY: the library gives `length` bytes valid during this call.
    handler(kind, unsafe { copy_bytes(data, length) }, flags, timestamp);
}

unsafe extern "C" fn audio_event(
    context: *mut c_void,
    kind: i32,
    data: *const u8,
    length: usize,
    flags: u32,
    rtp_timestamp: u32,
    host_nanoseconds: u64,
) {
    if context.is_null() {
        return;
    }
    // SAFETY: the context is the handler boxed at open, alive until close returned.
    let handler = unsafe { &*context.cast::<AudioHandler>() };
    // SAFETY: the library gives `length` bytes valid during this call.
    handler(kind, unsafe { copy_bytes(data, length) }, flags, rtp_timestamp, host_nanoseconds);
}

type StreamHandle = Guarded<TrailIDeviceStream, Context<StreamHandler>>;
type AudioHandle = Guarded<TrailIDeviceAudio, Context<AudioHandler>>;

pub(crate) struct NativeStream {
    inner: Arc<StreamHandle>,
}

impl NativeGeneration {
    /// Blocks until the library answered. `None` once the generation is closed.
    pub(crate) fn open_stream(
        &self,
        session: &str,
        timeout_seconds: u64,
        handler: StreamHandler,
    ) -> Option<(Option<NativeStream>, Option<Vec<u8>>)> {
        let session = c_text(session);
        self.call(|generation| {
            let context = Context::new(handler);
            let mut out = std::ptr::null_mut();
            // SAFETY: a live generation, a C string alive across the call, a context that lives with the stream and
            // a valid out pointer.
            let handle = unsafe {
                library::trail_idevice_generation_stream_open(
                    generation,
                    session.as_ptr(),
                    timeout_seconds,
                    Some(stream_event),
                    context.pointer(),
                    &mut out,
                )
            };
            let stream = (!handle.is_null()).then(|| NativeStream { inner: Arc::new(Guarded::new(handle, context)) });
            (stream, take_string(out))
        })
    }
}

impl NativeStream {
    pub(crate) fn request_keyframe(&self) {
        // SAFETY: the handle is live while the lock is held; the call only wakes the receive task.
        self.inner.peek(|handle| unsafe { library::trail_idevice_stream_request_keyframe(handle) });
    }

    /// Blocks until the library answered. `None` once the stream is closed.
    pub(crate) fn open_audio(&self, handler: AudioHandler) -> Option<(Option<NativeAudio>, Option<Vec<u8>>)> {
        self.inner.call(|stream| {
            let context = Context::new(handler);
            let mut out = std::ptr::null_mut();
            // SAFETY: a live stream, a context that lives with the sound handle and a valid out pointer.
            let handle = unsafe {
                library::trail_idevice_stream_audio_open(stream, Some(audio_event), context.pointer(), &mut out)
            };
            let audio = (!handle.is_null()).then(|| NativeAudio { inner: Arc::new(Guarded::new(handle, context)) });
            (audio, take_string(out))
        })
    }

    /// `None` when closed already, otherwise the JSON answer.
    pub(crate) fn close(&self) -> Option<Option<Vec<u8>>> {
        close_stream(&self.inner)
    }
}

fn close_stream(inner: &StreamHandle) -> Option<Option<Vec<u8>>> {
    inner.close(|handle| {
        let mut out = std::ptr::null_mut();
        // SAFETY: taken out of its owner, so closed once; `out` is valid.
        unsafe { library::trail_idevice_stream_close(handle, &mut out) };
        take_string(out)
    })
}

impl Drop for NativeStream {
    fn drop(&mut self) {
        if !self.inner.is_open() {
            return;
        }
        crate::STREAM_LOG.warning("physical device stream dropped without close", &[]);
        let inner = self.inner.clone();
        end_on_thread(move || {
            close_stream(&inner);
        });
    }
}

pub(crate) struct NativeAudio {
    inner: Arc<AudioHandle>,
}

impl NativeAudio {
    /// `None` when closed already, otherwise the JSON answer.
    pub(crate) fn close(&self) -> Option<Option<Vec<u8>>> {
        close_audio(&self.inner)
    }
}

fn close_audio(inner: &AudioHandle) -> Option<Option<Vec<u8>>> {
    inner.close(|handle| {
        let mut out = std::ptr::null_mut();
        // SAFETY: taken out of its owner, so closed once; `out` is valid.
        unsafe { library::trail_idevice_audio_close(handle, &mut out) };
        take_string(out)
    })
}

impl Drop for NativeAudio {
    fn drop(&mut self) {
        if !self.inner.is_open() {
            return;
        }
        crate::AUDIO_LOG.warning("physical device sound stream dropped without close", &[]);
        let inner = self.inner.clone();
        end_on_thread(move || {
            close_audio(&inner);
        });
    }
}
