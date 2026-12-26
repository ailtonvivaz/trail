//! Running a program as an administrator.
#![allow(unsafe_code)]

use std::ffi::OsStr;
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::Path;
use std::ptr::null_mut;

use windows_sys::Win32::Foundation::{ERROR_CANCELLED, HANDLE, WAIT_OBJECT_0};
use windows_sys::Win32::Security::{GetTokenInformation, TOKEN_ELEVATION, TOKEN_QUERY, TokenElevation};
use windows_sys::Win32::System::StationsAndDesktops::{
    GetProcessWindowStation, GetUserObjectInformationW, UOI_FLAGS, USEROBJECTFLAGS,
};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, GetExitCodeProcess, INFINITE, OpenProcessToken, WaitForSingleObject,
};
use windows_sys::Win32::UI::Shell::{
    SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SEE_MASK_NOCLOSEPROCESS, SHELLEXECUTEINFOW, ShellExecuteExW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{SW_HIDE, WSF_VISIBLE};
use windows_sys::core::w;

/// How this process can have a program run as an administrator.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AdministratorAccess {
    /// This process is one already: Windows asks nothing.
    Already,
    /// Windows asks the person at the computer.
    Asks,
    /// Nobody would see the question: this process has no desktop, as in a remote terminal.
    Unreachable,
}

pub fn administrator_access() -> io::Result<AdministratorAccess> {
    if is_elevated()? {
        return Ok(AdministratorAccess::Already);
    }
    Ok(if has_visible_desktop()? { AdministratorAccess::Asks } else { AdministratorAccess::Unreachable })
}

fn is_elevated() -> io::Result<bool> {
    let mut token: HANDLE = null_mut();
    // SAFETY: the process is this one and the token is written in place.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the token was just opened and nothing else closes it.
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let mut elevation = TOKEN_ELEVATION { TokenIsElevated: 0 };
    let mut length = 0;
    // SAFETY: the token is open and the structure has the size it says.
    let read = unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            TokenElevation,
            (&raw mut elevation).cast(),
            size_of::<TOKEN_ELEVATION>() as u32,
            &mut length,
        )
    };
    if read == 0 { Err(io::Error::last_os_error()) } else { Ok(elevation.TokenIsElevated != 0) }
}

fn has_visible_desktop() -> io::Result<bool> {
    // SAFETY: the structure is plain integers, for which zero is a value.
    let mut flags: USEROBJECTFLAGS = unsafe { zeroed() };
    // SAFETY: the station is this process's own, not to be closed, and the structure has the size it says.
    let read = unsafe {
        GetUserObjectInformationW(
            GetProcessWindowStation(),
            UOI_FLAGS,
            (&raw mut flags).cast(),
            size_of::<USEROBJECTFLAGS>() as u32,
            null_mut(),
        )
    };
    if read == 0 { Err(io::Error::last_os_error()) } else { Ok(flags.dwFlags & WSF_VISIBLE as u32 != 0) }
}

/// Runs `program` as an administrator, with no window of its own, and answers its exit code. Windows
/// asks the person first; their no is [`io::ErrorKind::PermissionDenied`]. Blocks until it ends.
pub fn run_as_administrator(program: &Path, arguments: &str) -> io::Result<u32> {
    let wide = |text: &OsStr| -> Vec<u16> { text.encode_wide().chain([0]).collect() };
    let (file, parameters) = (wide(program.as_os_str()), wide(OsStr::new(arguments)));
    // SAFETY: the structure is plain integers and pointers, for which zero is a value.
    let mut request: SHELLEXECUTEINFOW = unsafe { zeroed() };
    request.cbSize = size_of::<SHELLEXECUTEINFOW>() as u32;
    request.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    request.lpVerb = w!("runas");
    request.lpFile = file.as_ptr();
    request.lpParameters = parameters.as_ptr();
    request.nShow = SW_HIDE;
    // SAFETY: the texts end in zero and outlive the call.
    if unsafe { ShellExecuteExW(&mut request) } == 0 {
        let error = io::Error::last_os_error();
        let refused = error.raw_os_error() == Some(ERROR_CANCELLED as i32);
        return Err(if refused { io::Error::new(io::ErrorKind::PermissionDenied, error) } else { error });
    }
    if request.hProcess.is_null() {
        return Err(io::Error::other("Windows started the program without saying which process it is"));
    }
    // SAFETY: the handle was asked for and is this function's to close.
    let process = unsafe { OwnedHandle::from_raw_handle(request.hProcess) };
    let mut code = 0;
    // SAFETY: the handle is open through both calls and the code is written in place.
    let read = unsafe {
        WaitForSingleObject(process.as_raw_handle(), INFINITE) == WAIT_OBJECT_0
            && GetExitCodeProcess(process.as_raw_handle(), &mut code) != 0
    };
    if read { Ok(code) } else { Err(io::Error::last_os_error()) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn how_an_administrator_is_reached_can_be_told() {
        administrator_access().unwrap();
    }

    #[test]
    fn a_program_run_as_an_administrator_answers_its_exit_code() {
        // Anywhere else Windows would ask a person.
        if administrator_access().unwrap() != AdministratorAccess::Already {
            eprintln!("skipped: this process is not an administrator");
            return;
        }
        let shell = Path::new(&std::env::var_os("SystemRoot").unwrap()).join("System32").join("cmd.exe");
        assert_eq!(run_as_administrator(&shell, "/d /c exit 7").unwrap(), 7);
    }
}
