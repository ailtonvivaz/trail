//! What Windows knows about a service.
#![allow(unsafe_code)]

use std::io;
use std::mem::zeroed;
use std::ptr::null;

use windows_sys::Win32::Foundation::ERROR_SERVICE_DOES_NOT_EXIST;
use windows_sys::Win32::System::Services::{
    CloseServiceHandle, OpenSCManagerW, OpenServiceW, QueryServiceStatus, SC_HANDLE, SC_MANAGER_CONNECT,
    SERVICE_QUERY_STATUS, SERVICE_RUNNING, SERVICE_STATUS,
};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ServiceState {
    Missing,
    /// Installed and not running: stopped, paused, or on its way to or from running.
    Stopped,
    Running,
}

/// The state of the service called `name` (its own name, not the one shown to a person). Any user
/// may ask.
pub fn service_state(name: &str) -> io::Result<ServiceState> {
    // SAFETY: null names mean this computer and its active database.
    let manager = Handle::new(unsafe { OpenSCManagerW(null(), null(), SC_MANAGER_CONNECT) })?;
    let name: Vec<u16> = name.encode_utf16().chain([0]).collect();
    // SAFETY: the manager is open and the name ends in zero.
    let service = match Handle::new(unsafe { OpenServiceW(manager.0, name.as_ptr(), SERVICE_QUERY_STATUS) }) {
        Ok(service) => service,
        Err(error) if error.raw_os_error() == Some(ERROR_SERVICE_DOES_NOT_EXIST as i32) => {
            return Ok(ServiceState::Missing);
        }
        Err(error) => return Err(error),
    };
    // SAFETY: the structure is plain integers, for which zero is a value.
    let mut status: SERVICE_STATUS = unsafe { zeroed() };
    // SAFETY: the service is open and the structure is written in place.
    if unsafe { QueryServiceStatus(service.0, &mut status) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(if status.dwCurrentState == SERVICE_RUNNING { ServiceState::Running } else { ServiceState::Stopped })
}

pub(crate) struct Handle(pub(crate) SC_HANDLE);

impl Handle {
    pub(crate) fn new(handle: SC_HANDLE) -> io::Result<Self> {
        if handle.is_null() { Err(io::Error::last_os_error()) } else { Ok(Self(handle)) }
    }
}

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: the handle is open and closed once.
        unsafe { CloseServiceHandle(self.0) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_running_service_and_one_that_does_not_exist_are_told_apart() {
        // Remote procedure calls: Windows does not run without it.
        assert_eq!(service_state("RpcSs").unwrap(), ServiceState::Running);
        assert_eq!(service_state("Trail Service That Is Not There").unwrap(), ServiceState::Missing);
    }
}
