//! Other processes, and what this one hands to its children.
#![allow(unsafe_code)]

use std::io;
use std::mem::zeroed;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};

use windows_sys::Win32::Foundation::{
    ERROR_INVALID_PARAMETER, FILETIME, HANDLE_FLAG_INHERIT, INVALID_HANDLE_VALUE, SetHandleInformation, WAIT_OBJECT_0,
};
use windows_sys::Win32::System::Console::{
    GetConsoleWindow, GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
};
use windows_sys::Win32::System::Threading::{
    GetProcessId, GetProcessTimes, OpenProcess, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SYNCHRONIZE,
    WaitForSingleObject,
};

/// `None` when no process has this ID.
fn open(process_id: u32) -> io::Result<Option<OwnedHandle>> {
    // SAFETY: takes no pointer; the handle returned is this function's to own.
    let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SYNCHRONIZE, 0, process_id) };
    if handle.is_null() {
        let error = io::Error::last_os_error();
        return if error.raw_os_error() == Some(ERROR_INVALID_PARAMETER as i32) { Ok(None) } else { Err(error) };
    }
    // SAFETY: the handle was just opened and nothing else closes it.
    let process = unsafe { OwnedHandle::from_raw_handle(handle) };
    // Windows ignores the two lowest bits of an ID, and keeps a process that ended for as long as
    // someone holds a handle to it.
    // SAFETY: the handle is open through both calls.
    let gone = unsafe { GetProcessId(handle) != process_id || WaitForSingleObject(handle, 0) == WAIT_OBJECT_0 };
    Ok((!gone).then_some(process))
}

/// When the running process started, in 100 ns intervals since 1601-01-01; `None` when no process
/// has this ID.
pub fn process_start_time(process_id: u32) -> io::Result<Option<u64>> {
    let Some(process) = open(process_id)? else { return Ok(None) };
    // SAFETY: the structures are plain integers, for which zero is a value.
    let (mut created, mut exited, mut kernel, mut user): (FILETIME, FILETIME, FILETIME, FILETIME) =
        unsafe { (zeroed(), zeroed(), zeroed(), zeroed()) };
    // SAFETY: the handle is open through the call and the four structures are written in place.
    let read = unsafe { GetProcessTimes(process.as_raw_handle(), &mut created, &mut exited, &mut kernel, &mut user) };
    if read == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(Some(u64::from(created.dwHighDateTime) << 32 | u64::from(created.dwLowDateTime)))
}

/// Whether a process with this ID runs, including one this user may not open.
pub fn process_exists(process_id: u32) -> bool {
    !matches!(open(process_id), Ok(None))
}

/// Keeps this process's own input and output out of the children it starts from now on. A child
/// inherits every inheritable handle, not only the three it is given: a daemon started by a command
/// whose output is a pipe would hold that pipe open, and its reader would wait for the daemon.
pub fn keep_standard_handles_from_children() -> io::Result<()> {
    for which in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
        // SAFETY: takes no pointer; the handle stays this process's.
        let handle = unsafe { GetStdHandle(which) };
        if handle.is_null() || handle == INVALID_HANDLE_VALUE {
            continue;
        }
        // SAFETY: the handle is one of this process's standard ones, open for its whole life.
        if unsafe { SetHandleInformation(handle, HANDLE_FLAG_INHERIT, 0) } == 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok(())
}

/// Whether this process has a console a person could type in.
pub fn has_console_window() -> bool {
    // SAFETY: takes nothing and answers with a window or null.
    !unsafe { GetConsoleWindow() }.is_null()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_process_runs_and_an_ended_one_does_not() {
        let own = std::process::id();
        assert!(process_start_time(own).unwrap().is_some_and(|time| time > 0));
        assert!(process_exists(own));
        assert!(!process_exists(own + 1), "the ID next to a real one is nobody's");
        let mut child = std::process::Command::new("cmd.exe").args(["/c", "exit"]).spawn().unwrap();
        child.wait().unwrap();
        // The child's handle is still held here.
        assert_eq!(process_start_time(child.id()).unwrap(), None);
    }
}
