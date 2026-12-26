//! Being told when a USB device is plugged in or out, or gets another driver.
#![allow(unsafe_code)]

use std::ffi::c_void;
use std::io;
use std::mem::{size_of, zeroed};
use std::ptr::null_mut;

use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
    CM_NOTIFY_ACTION, CM_NOTIFY_EVENT_DATA, CM_NOTIFY_FILTER, CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE,
    CM_Register_Notification, CM_Unregister_Notification, CR_SUCCESS, HCMNOTIFICATION,
};
use windows_sys::Win32::Devices::Usb::GUID_DEVINTERFACE_USB_DEVICE;
use windows_sys::Win32::Foundation::ERROR_SUCCESS;

type OnChange = Box<dyn Fn() + Send + Sync>;

/// Calls back at each USB device plugged in or out, until dropped. A new driver takes the device
/// away and brings it back, so it is told too.
pub struct UsbWatch {
    registration: HCMNOTIFICATION,
    /// What the system calls back with; freed after the registration ends.
    on_change: *mut OnChange,
}

// SAFETY: the registration may be ended from any thread, and the callback is `Send` and `Sync`.
unsafe impl Send for UsbWatch {}

impl UsbWatch {
    /// `on_change` runs on a thread of the system and must not drop the watch.
    pub fn new(on_change: impl Fn() + Send + Sync + 'static) -> io::Result<Self> {
        let mut watch = Self { registration: null_mut(), on_change: Box::into_raw(Box::new(Box::new(on_change))) };
        // SAFETY: the structure is plain integers, for which zero is a value.
        let mut filter: CM_NOTIFY_FILTER = unsafe { zeroed() };
        filter.cbSize = size_of::<CM_NOTIFY_FILTER>() as u32;
        filter.FilterType = CM_NOTIFY_FILTER_TYPE_DEVICEINTERFACE;
        filter.u.DeviceInterface.ClassGuid = GUID_DEVINTERFACE_USB_DEVICE;
        // SAFETY: the context is live until `drop` has ended the registration, and the handle is written
        // before the call returns.
        let status = unsafe {
            CM_Register_Notification(
                &filter,
                watch.on_change.cast_const().cast(),
                Some(usb_changed),
                &mut watch.registration,
            )
        };
        if status == CR_SUCCESS {
            return Ok(watch);
        }
        Err(io::Error::other(format!("USB devices could not be watched (configuration manager error {status})")))
    }
}

impl Drop for UsbWatch {
    fn drop(&mut self) {
        // SAFETY: the registration is ended once, and the call returns only after a running callback has.
        // Nothing uses the context from then on.
        unsafe {
            if !self.registration.is_null() {
                CM_Unregister_Notification(self.registration);
            }
            drop(Box::from_raw(self.on_change));
        }
    }
}

unsafe extern "system" fn usb_changed(
    _: HCMNOTIFICATION,
    context: *const c_void,
    _: CM_NOTIFY_ACTION,
    _: *const CM_NOTIFY_EVENT_DATA,
    _: u32,
) -> u32 {
    // SAFETY: the context is the callback `UsbWatch` keeps while it is registered.
    let on_change = unsafe { &*context.cast::<OnChange>() };
    on_change();
    ERROR_SUCCESS
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usb_devices_can_be_watched() {
        drop(UsbWatch::new(|| {}).unwrap());
    }
}
