//! The only place that touches the C ABI of the library. It owns every handle, C string and callback context:
//! a context is freed only after the call that ends its callbacks returned, and a handle only after every call
//! using it returned.

mod channel;
mod generation;
mod host;
mod media;
#[cfg(test)]
mod tests;
mod tools;

use std::ffi::{CStr, CString, c_char, c_void};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, RwLock, RwLockReadGuard};

pub(crate) use channel::{ByteHandler, ChannelHandler, NativeByteChannel, NativeChannel};
pub(crate) use generation::{GenerationHandler, NativeGeneration};
pub(crate) use host::{
    NativePresence, PRESENCE_EVENT_ALIVE, PRESENCE_EVENT_LOST, PresenceHandler, abi_version, clear_direct_endpoint,
    ddi_status_json, lockdown_display_json, lockdown_enable_wifi_json, lockdown_regional_json,
    lockdown_regional_set_json, lockdown_values_json, restart_json, set_direct_endpoint,
};
pub(crate) use media::{AudioHandler, NativeAudio, NativeStream, StreamHandler};
pub(crate) use tools::ChannelOpening;
pub(crate) use trail_idevice::TrailIDeviceTouchContact as TouchContact;

/// The bytes a call produced and its JSON answer.
pub(super) type DataAnswer = (Option<Vec<u8>>, Option<Vec<u8>>);

/// Calls in flight that a generation's close waits for before it frees its handle.
pub(crate) type Drain = Arc<RwLock<()>>;

pub(super) fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub(super) fn in_flight(drain: &RwLock<()>) -> RwLockReadGuard<'_, ()> {
    drain.read().unwrap_or_else(PoisonError::into_inner)
}

/// A library handle. The library's handles may be used from any thread; the wrappers order their use and release.
pub(super) struct Handle<T>(pub(super) *mut T);

impl<T> Clone for Handle<T> {
    fn clone(&self) -> Self {
        *self
    }
}

impl<T> Copy for Handle<T> {}

// SAFETY: the library's handles are not tied to the thread that opened them.
unsafe impl<T> Send for Handle<T> {}
// SAFETY: concurrent calls on one handle are allowed by the C ABI; freeing is ordered by `Guarded`.
unsafe impl<T> Sync for Handle<T> {}

/// The callback context handed to the library: a heap value that lives exactly as long as this owner.
pub(super) struct Context<T: Send + Sync>(*mut T);

// SAFETY: the pointer owns a `T` that is itself `Send + Sync`.
unsafe impl<T: Send + Sync> Send for Context<T> {}
// SAFETY: as above; shared access only hands the address to the library.
unsafe impl<T: Send + Sync> Sync for Context<T> {}

impl<T: Send + Sync> Context<T> {
    pub(super) fn new(value: T) -> Self {
        Self(Box::into_raw(Box::new(value)))
    }

    pub(super) fn pointer(&self) -> *mut c_void {
        self.0.cast()
    }
}

impl<T: Send + Sync> Drop for Context<T> {
    fn drop(&mut self) {
        // SAFETY: the pointer came from `Box::into_raw` and is freed only here. Owners drop a context only when
        // the library can no longer call back with it.
        drop(unsafe { Box::from_raw(self.0) });
    }
}

/// One open handle with what must live as long as it, taken out exactly once to be closed.
pub(super) struct Guarded<T, K> {
    state: Mutex<Option<(Handle<T>, K)>>,
    calls: RwLock<()>,
}

impl<T, K> Guarded<T, K> {
    pub(super) fn new(handle: *mut T, kept: K) -> Self {
        Self { state: Mutex::new(Some((Handle(handle), kept))), calls: RwLock::new(()) }
    }

    /// A blocking call on the live handle; `None` once closed. The handle is read under the lock and used outside
    /// it, so a callback never waits for a call in flight.
    pub(super) fn call<R>(&self, body: impl FnOnce(*mut T) -> R) -> Option<R> {
        let _call = in_flight(&self.calls);
        let handle = lock(&self.state).as_ref().map(|(handle, _)| *handle)?;
        Some(body(handle.0))
    }

    /// A call that never blocks, made under the lock so the handle cannot be freed during it.
    pub(super) fn peek<R>(&self, body: impl FnOnce(*mut T) -> R) -> Option<R> {
        lock(&self.state).as_ref().map(|(handle, _)| body(handle.0))
    }

    /// Takes the handle out, waits for the calls in flight and runs `close` outside the lock: the library's closes
    /// join threads whose callbacks must never wait on it. What was kept is dropped after `close` returned.
    pub(super) fn close<R>(&self, close: impl FnOnce(*mut T) -> R) -> Option<R> {
        let taken = lock(&self.state).take();
        let (handle, kept) = taken?;
        let _exclusive = self.calls.write().unwrap_or_else(PoisonError::into_inner);
        let result = close(handle.0);
        drop(kept);
        Some(result)
    }

    pub(super) fn is_open(&self) -> bool {
        lock(&self.state).is_some()
    }
}

/// Ends a handle that was dropped without being closed. The library's closes block and the drop may run on the
/// library's own thread, so the work goes to a thread of its own.
pub(super) fn end_on_thread(end: impl FnOnce() + Send + 'static) {
    if let Err(error) = std::thread::Builder::new().name("trail-idevice-end".into()).spawn(end) {
        crate::LIBRARY_LOG.warning(
            "a physical device handle could not be ended",
            &[("error", trail_logging::LogValue::error(&error))],
        );
    }
}

/// `text` as a C string, cut at the first NUL.
pub(super) fn c_text(text: &str) -> CString {
    let end = text.find('\0').unwrap_or(text.len());
    CString::new(&text.as_bytes()[..end]).unwrap_or_default()
}

pub(super) fn optional_pointer(text: &Option<CString>) -> *const c_char {
    text.as_ref().map_or(std::ptr::null(), |text| text.as_ptr())
}

/// Copies and frees a string the library returned.
pub(super) fn take_string(raw: *mut c_char) -> Option<Vec<u8>> {
    if raw.is_null() {
        return None;
    }
    // SAFETY: a non-null string from the library is NUL-terminated and owned by the caller until freed.
    let bytes = unsafe { CStr::from_ptr(raw) }.to_bytes().to_vec();
    // SAFETY: `raw` came from the library and is freed once, here.
    unsafe { trail_idevice::trail_idevice_string_free(raw) };
    Some(bytes)
}

/// Copies and frees bytes the library returned.
pub(super) fn take_bytes(data: *mut u8, length: usize) -> Option<Vec<u8>> {
    if data.is_null() {
        return None;
    }
    // SAFETY: a non-null buffer from the library holds `length` initialized bytes.
    let bytes = unsafe { std::slice::from_raw_parts(data, length) }.to_vec();
    // SAFETY: exactly the pointer and length the library returned, freed once.
    unsafe { trail_idevice::trail_idevice_bytes_free(data, length) };
    Some(bytes)
}

/// The bytes a callback was given, copied: they are valid only during the call.
///
/// # Safety
/// `data` must be null or point to `length` readable bytes.
pub(super) unsafe fn copy_bytes(data: *const u8, length: usize) -> Vec<u8> {
    if data.is_null() || length == 0 {
        return Vec::new();
    }
    // SAFETY: the caller guarantees `length` readable bytes.
    unsafe { std::slice::from_raw_parts(data, length) }.to_vec()
}
