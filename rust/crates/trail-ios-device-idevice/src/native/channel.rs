//! The event channels and the raw byte channel of a generation.

use std::ffi::{CStr, c_char, c_void};
use std::sync::Arc;

use trail_idevice as library;
use trail_idevice::{TrailIDeviceByteChannel, TrailIDeviceChannel, TrailIDeviceGeneration};

use super::{Context, Drain, Guarded, NativeGeneration, copy_bytes, end_on_thread, in_flight, take_string};

/// One event as JSON, on the generation thread.
pub(crate) type ChannelHandler = Box<dyn Fn(Vec<u8>) + Send + Sync>;
/// Kind and bytes, on the generation thread.
pub(crate) type ByteHandler = Box<dyn Fn(i32, Vec<u8>) + Send + Sync>;

unsafe extern "C" fn channel_event(context: *mut c_void, event_json: *const c_char) {
    if context.is_null() || event_json.is_null() {
        return;
    }
    // SAFETY: the context is the handler boxed at open, alive until close returned.
    let handler = unsafe { &*context.cast::<ChannelHandler>() };
    // SAFETY: a NUL-terminated string valid during this call.
    handler(unsafe { CStr::from_ptr(event_json) }.to_bytes().to_vec());
}

unsafe extern "C" fn byte_event(context: *mut c_void, kind: i32, bytes: *const u8, length: usize) {
    if context.is_null() {
        return;
    }
    // SAFETY: the context is the handler boxed at open, alive until close returned.
    let handler = unsafe { &*context.cast::<ByteHandler>() };
    // SAFETY: the library gives `length` bytes valid during this call.
    handler(kind, unsafe { copy_bytes(bytes, length) });
}

type ChannelHandle = Guarded<TrailIDeviceChannel, Context<ChannelHandler>>;
type ByteHandle = Guarded<TrailIDeviceByteChannel, Context<ByteHandler>>;

pub(crate) struct NativeChannel {
    inner: Arc<ChannelHandle>,
    drain: Drain,
}

impl NativeGeneration {
    /// Opens one event channel with `open`, which calls the library with the live generation, the callback, its
    /// context and the out pointer. Blocks until the library answered. `None` once the generation is closed.
    pub(super) fn open_channel(
        &self,
        handler: ChannelHandler,
        open: impl FnOnce(
            *mut TrailIDeviceGeneration,
            library::TrailIDeviceChannelCallback,
            *mut c_void,
            *mut *mut c_char,
        ) -> *mut TrailIDeviceChannel,
    ) -> Option<(Option<NativeChannel>, Option<Vec<u8>>)> {
        let drain = self.drain();
        self.call(|generation| {
            let context = Context::new(handler);
            let mut out = std::ptr::null_mut();
            let handle = open(generation, Some(channel_event), context.pointer(), &mut out);
            let channel =
                (!handle.is_null()).then(|| NativeChannel { inner: Arc::new(Guarded::new(handle, context)), drain });
            (channel, take_string(out))
        })
    }

    /// Opens the remote accessibility byte channel within `timeout_milliseconds`.
    pub(crate) fn open_remote_ax(
        &self,
        timeout_milliseconds: u64,
        handler: ByteHandler,
    ) -> Option<(Option<NativeByteChannel>, Option<Vec<u8>>)> {
        let drain = self.drain();
        self.call(|generation| {
            let context = Context::new(handler);
            let mut out = std::ptr::null_mut();
            // SAFETY: a live generation, a context that lives with the channel and a valid out pointer.
            let handle = unsafe {
                library::trail_idevice_generation_remote_ax_open(
                    generation,
                    Some(byte_event),
                    context.pointer(),
                    timeout_milliseconds,
                    &mut out,
                )
            };
            let channel = (!handle.is_null())
                .then(|| NativeByteChannel { inner: Arc::new(Guarded::new(handle, context)), drain });
            (channel, take_string(out))
        })
    }
}

impl NativeChannel {
    /// `None` when closed already, otherwise the JSON answer.
    pub(crate) fn close(&self) -> Option<Option<Vec<u8>>> {
        close_channel(&self.inner, &self.drain)
    }
}

fn close_channel(inner: &ChannelHandle, drain: &Drain) -> Option<Option<Vec<u8>>> {
    let _call = in_flight(drain);
    inner.close(|handle| {
        let mut out = std::ptr::null_mut();
        // SAFETY: taken out of its owner, so closed once; the handle stays valid after its generation ended.
        unsafe { library::trail_idevice_channel_close(handle, &mut out) };
        take_string(out)
    })
}

impl Drop for NativeChannel {
    fn drop(&mut self) {
        if !self.inner.is_open() {
            return;
        }
        crate::CHANNEL_LOG.warning("physical device channel dropped without close", &[]);
        let (inner, drain) = (self.inner.clone(), self.drain.clone());
        end_on_thread(move || {
            close_channel(&inner, &drain);
        });
    }
}

pub(crate) struct NativeByteChannel {
    inner: Arc<ByteHandle>,
    drain: Drain,
}

impl NativeByteChannel {
    /// `None` when closed; `Err` carries the library's JSON (empty when it gave none).
    pub(crate) fn write(&self, data: &[u8]) -> Option<Result<(), Vec<u8>>> {
        let _call = in_flight(&self.drain);
        self.inner.call(|handle| {
            let mut out = std::ptr::null_mut();
            // SAFETY: a live channel, `data.len()` readable bytes and a valid out pointer.
            let queued =
                unsafe { library::trail_idevice_byte_channel_write(handle, data.as_ptr(), data.len(), &mut out) };
            let json = take_string(out);
            if queued { Ok(()) } else { Err(json.unwrap_or_default()) }
        })
    }

    pub(crate) fn close(&self) {
        close_byte_channel(&self.inner, &self.drain);
    }
}

fn close_byte_channel(inner: &ByteHandle, drain: &Drain) {
    let _call = in_flight(drain);
    // SAFETY: taken out of its owner, so closed once, after the writes in flight.
    inner.close(|handle| unsafe { library::trail_idevice_byte_channel_close(handle) });
}

impl Drop for NativeByteChannel {
    fn drop(&mut self) {
        if !self.inner.is_open() {
            return;
        }
        crate::REMOTE_AX_LOG.warning("remote AX channel dropped without close", &[]);
        let (inner, drain) = (self.inner.clone(), self.drain.clone());
        end_on_thread(move || close_byte_channel(&inner, &drain));
    }
}
