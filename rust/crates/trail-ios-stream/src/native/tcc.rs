//! The privacy system's own answer, which has no public API.

use std::ffi::c_void;
use std::sync::LazyLock;

use objc2_core_foundation::{CFDictionary, CFString};

type Preflight = unsafe extern "C" fn(*const CFString, *const CFDictionary) -> i32;

static PREFLIGHT: LazyLock<Option<Preflight>> = LazyLock::new(|| {
    // SAFETY: a NUL-terminated path; the library stays loaded for the life of the process.
    let library =
        unsafe { libc::dlopen(c"/System/Library/PrivateFrameworks/TCC.framework/TCC".as_ptr(), libc::RTLD_NOW) };
    if library.is_null() {
        return None;
    }
    // SAFETY: the handle is valid and the name is NUL-terminated.
    let symbol = unsafe { libc::dlsym(library, c"TCCAccessPreflight".as_ptr()) };
    // SAFETY: the symbol is that function, which takes a service name and options.
    (!symbol.is_null()).then(|| unsafe { std::mem::transmute::<*mut c_void, Preflight>(symbol) })
});

/// What macOS has on record for System Audio Recording and the responsible app, without ever
/// showing a prompt; `None` when this macOS does not let it be read.
pub fn audio_capture_preflight() -> Option<i32> {
    let preflight = (*PREFLIGHT)?;
    let service = CFString::from_static_str("kTCCServiceAudioCapture");
    // SAFETY: the string is alive for the call and no options are passed.
    Some(unsafe { preflight(&*service, std::ptr::null()) })
}
