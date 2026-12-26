//! Being told when a service is installed, removed, started or stopped.
#![allow(unsafe_code)]

use std::ffi::c_void;
use std::io;
use std::ptr::null;

use windows_sys::Win32::Foundation::ERROR_SUCCESS;
use windows_sys::Win32::System::Services::{
    OpenSCManagerW, OpenServiceW, PSC_NOTIFICATION_REGISTRATION, SC_EVENT_DATABASE_CHANGE, SC_EVENT_STATUS_CHANGE,
    SC_EVENT_TYPE, SC_MANAGER_CONNECT, SC_MANAGER_ENUMERATE_SERVICE, SERVICE_NOTIFY_DELETE_PENDING,
    SERVICE_QUERY_STATUS, SubscribeServiceChangeNotifications, UnsubscribeServiceChangeNotifications,
};

use crate::service::Handle;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceChange {
    /// Services came or went.
    Installed,
    /// The service watched started, stopped or is about to.
    State,
    /// The service watched is being removed. Windows removes it only once every watch of it is
    /// dropped.
    Removing,
}

type OnChange = Box<dyn Fn(ServiceChange) + Send + Sync>;

/// Calls back at each change, until dropped. Windows may also call back once as the watch begins, so
/// a callback never answers with a new watch of the same thing.
pub struct ServiceWatch {
    registration: PSC_NOTIFICATION_REGISTRATION,
    /// What the system calls back with; freed after the registration ends.
    context: *mut Context,
    /// Kept open while something is registered on it.
    _handle: Handle,
}

struct Context {
    event: SC_EVENT_TYPE,
    on_change: OnChange,
}

// SAFETY: the registration may be ended from any thread, and the callback is `Send` and `Sync`.
unsafe impl Send for ServiceWatch {}

impl ServiceWatch {
    /// Tells that services came or went, whichever they are. `on_change` runs on a thread of the
    /// system and must not drop the watch.
    pub fn installed(on_change: impl Fn(ServiceChange) + Send + Sync + 'static) -> io::Result<Self> {
        Self::register(manager()?, SC_EVENT_DATABASE_CHANGE, Box::new(on_change))
    }

    /// Follows one service; fails while it is not installed. `on_change` as in [`Self::installed`].
    pub fn state(service: &str, on_change: impl Fn(ServiceChange) + Send + Sync + 'static) -> io::Result<Self> {
        let manager = manager()?;
        let name: Vec<u16> = service.encode_utf16().chain([0]).collect();
        // SAFETY: the manager is open and the name ends in zero.
        let service = Handle::new(unsafe { OpenServiceW(manager.0, name.as_ptr(), SERVICE_QUERY_STATUS) })?;
        Self::register(service, SC_EVENT_STATUS_CHANGE, Box::new(on_change))
    }

    fn register(handle: Handle, event: SC_EVENT_TYPE, on_change: OnChange) -> io::Result<Self> {
        let context = Box::into_raw(Box::new(Context { event, on_change }));
        let mut registration: PSC_NOTIFICATION_REGISTRATION = 0;
        // SAFETY: the handle is open, the context is live until `drop` has ended the registration, and
        // the registration is written before the call returns.
        let status = unsafe {
            SubscribeServiceChangeNotifications(
                handle.0,
                event,
                Some(service_changed),
                context.cast_const().cast(),
                &mut registration,
            )
        };
        if status != ERROR_SUCCESS {
            // SAFETY: nothing was registered, so nobody else has the context.
            drop(unsafe { Box::from_raw(context) });
            return Err(io::Error::from_raw_os_error(status as i32));
        }
        Ok(Self { registration, context, _handle: handle })
    }
}

fn manager() -> io::Result<Handle> {
    // SAFETY: null names mean this computer and its active database.
    Handle::new(unsafe { OpenSCManagerW(null(), null(), SC_MANAGER_CONNECT | SC_MANAGER_ENUMERATE_SERVICE) })
}

impl Drop for ServiceWatch {
    fn drop(&mut self) {
        // SAFETY: the registration is ended once, and the call returns only after a running callback
        // has. Nothing uses the context from then on.
        unsafe {
            UnsubscribeServiceChangeNotifications(self.registration);
            drop(Box::from_raw(self.context));
        }
    }
}

unsafe extern "system" fn service_changed(notified: u32, context: *const c_void) {
    // SAFETY: the context is what `ServiceWatch` keeps while it is registered.
    let context = unsafe { &*context.cast::<Context>() };
    (context.on_change)(if context.event == SC_EVENT_DATABASE_CHANGE {
        ServiceChange::Installed
    } else if notified & SERVICE_NOTIFY_DELETE_PENDING != 0 {
        ServiceChange::Removing
    } else {
        ServiceChange::State
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_service_is_watched_only_while_it_is_installed() {
        // Remote procedure calls: Windows does not run without it.
        drop(ServiceWatch::state("RpcSs", |_| {}).unwrap());
        drop(ServiceWatch::installed(|_| {}).unwrap());
        assert!(ServiceWatch::state("Trail Service That Is Not There", |_| {}).is_err());
    }
}
