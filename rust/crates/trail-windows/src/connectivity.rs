//! Whether the computer has a network, as Windows reports it.
#![allow(unsafe_code)]

use std::ffi::c_void;
use std::io;
use std::ptr::null_mut;

use windows_sys::Win32::Foundation::{HANDLE, NO_ERROR};
use windows_sys::Win32::NetworkManagement::IpHelper::{CancelMibChangeNotify2, NotifyNetworkConnectivityHintChange};
use windows_sys::Win32::Networking::WinSock::{
    NL_NETWORK_CONNECTIVITY_HINT, NetworkConnectivityLevelHintNone, NetworkConnectivityLevelHintUnknown,
};

type OnChange = Box<dyn Fn(bool) + Send + Sync>;

/// Says whether there is a network, first as it is now and then at every change, until dropped.
pub struct ConnectivityWatch {
    registration: HANDLE,
    /// What the system calls back with; freed after the registration ends.
    on_change: *mut OnChange,
}

// SAFETY: the registration may be ended from any thread, and the callback is `Send` and `Sync`.
unsafe impl Send for ConnectivityWatch {}

impl ConnectivityWatch {
    /// `on_change` runs on a thread of the system and must not drop the watch.
    pub fn new(on_change: impl Fn(bool) + Send + Sync + 'static) -> io::Result<Self> {
        let mut watch = Self { registration: null_mut(), on_change: Box::into_raw(Box::new(Box::new(on_change))) };
        // SAFETY: the context is live until `drop` has ended the registration, and the handle is written
        // before the call returns.
        let status = unsafe {
            NotifyNetworkConnectivityHintChange(
                Some(connectivity_changed),
                watch.on_change.cast_const().cast(),
                true,
                &mut watch.registration,
            )
        };
        if status == NO_ERROR { Ok(watch) } else { Err(io::Error::from_raw_os_error(status as i32)) }
    }
}

impl Drop for ConnectivityWatch {
    fn drop(&mut self) {
        // SAFETY: the registration is ended once, and the call returns only after a running callback has.
        // Nothing uses the context from then on.
        unsafe {
            if !self.registration.is_null() {
                CancelMibChangeNotify2(self.registration);
            }
            drop(Box::from_raw(self.on_change));
        }
    }
}

unsafe extern "system" fn connectivity_changed(context: *const c_void, hint: NL_NETWORK_CONNECTIVITY_HINT) {
    // Windows has not found out yet; it calls again when it has.
    if hint.ConnectivityLevel == NetworkConnectivityLevelHintUnknown {
        return;
    }
    // SAFETY: the context is the callback `ConnectivityWatch` keeps while it is registered.
    let on_change = unsafe { &*context.cast::<OnChange>() };
    on_change(hint.ConnectivityLevel != NetworkConnectivityLevelHintNone);
}
