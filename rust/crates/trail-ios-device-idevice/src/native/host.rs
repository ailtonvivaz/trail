//! The calls that take a UDID instead of a generation, and the heartbeat presence.

use std::ffi::{CStr, c_char, c_void};
use std::sync::Arc;

use trail_idevice as library;
use trail_idevice::TrailIDevicePresence;
pub(crate) use trail_idevice::{PRESENCE_EVENT_ALIVE, PRESENCE_EVENT_LOST};

use super::{Context, Guarded, c_text, end_on_thread, optional_pointer, take_string};

pub(crate) fn abi_version() -> u32 {
    library::trail_idevice_abi_version()
}

pub(crate) fn lockdown_values_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    take_string(unsafe { library::trail_idevice_lockdown_values_json(udid.as_ptr(), transport) })
}

pub(crate) fn restart_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: the C string lives across the synchronous call.
    take_string(unsafe { library::trail_idevice_restart_json(udid.as_ptr(), transport) })
}

pub(crate) fn lockdown_enable_wifi_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    take_string(unsafe { library::trail_idevice_lockdown_enable_wifi_json(udid.as_ptr(), transport) })
}

pub(crate) fn lockdown_display_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    take_string(unsafe { library::trail_idevice_lockdown_display_json(udid.as_ptr(), transport) })
}

pub(crate) fn ddi_status_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    take_string(unsafe { library::trail_idevice_ddi_status_json(udid.as_ptr(), transport) })
}

pub(crate) fn lockdown_regional_json(udid: &str, transport: u32) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    take_string(unsafe { library::trail_idevice_lockdown_regional_json(udid.as_ptr(), transport) })
}

pub(crate) fn lockdown_regional_set_json(
    udid: &str,
    transport: u32,
    language: Option<&str>,
    locale: Option<&str>,
) -> Option<Vec<u8>> {
    let udid = c_text(udid);
    let (language, locale) = (language.map(c_text), locale.map(c_text));
    // SAFETY: C strings, or null for a value left alone, all alive across the call.
    take_string(unsafe {
        library::trail_idevice_lockdown_regional_set_json(
            udid.as_ptr(),
            transport,
            optional_pointer(&language),
            optional_pointer(&locale),
        )
    })
}

pub(crate) fn set_direct_endpoint(udid: &str, ip: &str, pair_record: &[u8]) -> Option<Vec<u8>> {
    let (udid, ip) = (c_text(udid), c_text(ip));
    // SAFETY: C strings alive across the call and `pair_record.len()` readable bytes.
    take_string(unsafe {
        library::trail_idevice_direct_endpoint_set(udid.as_ptr(), ip.as_ptr(), pair_record.as_ptr(), pair_record.len())
    })
}

pub(crate) fn clear_direct_endpoint(udid: &str) {
    let udid = c_text(udid);
    // SAFETY: a C string alive across the call.
    unsafe { library::trail_idevice_direct_endpoint_clear(udid.as_ptr()) };
}

/// Event code and JSON, on the presence thread.
pub(crate) type PresenceHandler = Box<dyn Fn(i32, &[u8]) + Send + Sync>;

unsafe extern "C" fn presence_event(context: *mut c_void, kind: i32, json: *const c_char) {
    if context.is_null() || json.is_null() {
        return;
    }
    // SAFETY: the context is the handler boxed at open, alive until close returned.
    let handler = unsafe { &*context.cast::<PresenceHandler>() };
    // SAFETY: a NUL-terminated string valid during this call.
    handler(kind, unsafe { CStr::from_ptr(json) }.to_bytes());
}

type PresenceHandle = Guarded<TrailIDevicePresence, Context<PresenceHandler>>;

pub(crate) struct NativePresence {
    inner: Arc<PresenceHandle>,
}

impl NativePresence {
    /// `Err` carries the library's JSON error, when it gave one.
    pub(crate) fn open(udid: &str, handler: PresenceHandler) -> Result<Self, Option<Vec<u8>>> {
        let udid = c_text(udid);
        let context = Context::new(handler);
        let mut error = std::ptr::null_mut();
        // SAFETY: a C string alive across the call, a context that lives with the handle and a valid out pointer.
        let handle = unsafe {
            library::trail_idevice_presence_open(udid.as_ptr(), Some(presence_event), context.pointer(), &mut error)
        };
        let error = take_string(error);
        if handle.is_null() {
            return Err(error);
        }
        Ok(Self { inner: Arc::new(Guarded::new(handle, context)) })
    }

    /// Returns once the library's thread ended; no callback fires afterwards.
    pub(crate) fn close(&self) {
        close_presence(&self.inner);
    }
}

fn close_presence(inner: &PresenceHandle) {
    // SAFETY: taken out of its owner, so closed once.
    inner.close(|handle| unsafe { library::trail_idevice_presence_close(handle) });
}

impl Drop for NativePresence {
    fn drop(&mut self) {
        if self.inner.is_open() {
            let inner = self.inner.clone();
            end_on_thread(move || close_presence(&inner));
        }
    }
}
