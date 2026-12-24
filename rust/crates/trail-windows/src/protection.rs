//! Who may open a file or folder: what the owner and the mode of a file say on Unix, read from and
//! written to its access list.
//!
//! "Only this user" lets in the system and the computer's administrators too: they can open any
//! file, as root can on Unix.
#![allow(unsafe_code)]

use std::fs::File;
use std::io;
use std::mem::size_of;
use std::os::windows::fs::OpenOptionsExt;
use std::os::windows::io::AsRawHandle;
use std::path::Path;
use std::ptr::{null, null_mut};
use std::sync::OnceLock;

use windows_sys::Win32::Foundation::{CloseHandle, GENERIC_WRITE, HANDLE, LocalFree};
use windows_sys::Win32::Security::Authorization::{
    ConvertSidToStringSidW, ConvertStringSecurityDescriptorToSecurityDescriptorW, GetSecurityInfo, SDDL_REVISION_1,
    SE_FILE_OBJECT, SetSecurityInfo,
};
use windows_sys::Win32::Security::{
    ACCESS_ALLOWED_ACE, ACE_HEADER, ACL, DACL_SECURITY_INFORMATION, EqualSid, GetAce, GetSecurityDescriptorControl,
    GetSecurityDescriptorDacl, GetSecurityDescriptorOwner, GetTokenInformation, IsWellKnownSid,
    OWNER_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR, PSID, SE_DACL_PROTECTED,
    TOKEN_QUERY, TOKEN_USER, TokenUser, WinBuiltinAdministratorsSid, WinCreatorOwnerRightsSid, WinCreatorOwnerSid,
    WinLocalSystemSid,
};
use windows_sys::Win32::Storage::FileSystem::{
    FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_READ_ATTRIBUTES, READ_CONTROL, WRITE_DAC,
    WRITE_OWNER,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};

/// `ACCESS_ALLOWED_ACE_TYPE` and `ACCESS_DENIED_ACE_TYPE` of `winnt.h`.
const ACCESS_ALLOWED: u8 = 0;
const ACCESS_DENIED: u8 = 1;

/// What an entry's owner and access list say.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Protection {
    /// It belongs to this user, or to the system or the administrators, who own what an elevated
    /// process creates.
    pub owned_by_user: bool,
    /// Nobody else has any access to it.
    pub user_only: bool,
    /// Its rules follow those of the folder it is in, so whoever is later let into that folder
    /// gets into this entry too.
    pub inherits: bool,
}

/// Memory the system allocated for this process to free.
struct Local(*mut core::ffi::c_void);

impl Drop for Local {
    fn drop(&mut self) {
        // SAFETY: the pointer came from a call that hands the memory over, and is freed once. A
        // null one is ignored.
        unsafe { LocalFree(self.0) };
    }
}

/// Opens the file or folder at `path` to read and change its protection; a link is opened itself,
/// not followed.
pub fn open_entry(path: &Path) -> io::Result<File> {
    let open = |access: u32| {
        File::options()
            .access_mode(access)
            .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
            .open(path)
    };
    let read = FILE_READ_ATTRIBUTES | READ_CONTROL;
    // An owner may always change the access list, and another user's entry can only be looked at.
    open(read | WRITE_DAC | WRITE_OWNER).or_else(|_| open(read | WRITE_DAC)).or_else(|_| open(read))
}

/// Creates the file at `path`, which must not exist, for writing by this user alone. Nobody else
/// can open it before its access list is in place, nor while it is open.
pub fn create_private_file(path: &Path) -> io::Result<File> {
    let file = File::options()
        .write(true)
        .create_new(true)
        .access_mode(GENERIC_WRITE | FILE_READ_ATTRIBUTES | READ_CONTROL | WRITE_DAC | WRITE_OWNER)
        .share_mode(0)
        .open(path)?;
    restrict_to_user(&file, false)?;
    Ok(file)
}

/// The protection of an open file or folder.
pub fn protection(entry: &File) -> io::Result<Protection> {
    let (mut owner, mut list, mut descriptor): (PSID, *mut ACL, PSECURITY_DESCRIPTOR) =
        (null_mut(), null_mut(), null_mut());
    // SAFETY: the handle is open through the call; the pointers written point inside `descriptor`,
    // which this function frees after its last use of them.
    let error = unsafe {
        GetSecurityInfo(
            entry.as_raw_handle(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            null_mut(),
            &mut list,
            null_mut(),
            &mut descriptor,
        )
    };
    if error != 0 {
        return Err(io::Error::from_raw_os_error(error as i32));
    }
    let _descriptor = Local(descriptor);
    let (mut control, mut revision) = (0, 0);
    // SAFETY: the descriptor is valid while `_descriptor` lives.
    if unsafe { GetSecurityDescriptorControl(descriptor, &mut control, &mut revision) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let user = user()?;
    // SAFETY: `owner` and `list` are valid while `_descriptor` lives.
    let (owned_by_user, user_only) = unsafe { (is_trusted(owner, user), only_trusted(list, user)?) };
    Ok(Protection { owned_by_user, user_only, inherits: control & SE_DACL_PROTECTED == 0 })
}

/// Lets only this user open the entry, and what is created inside it when it is a folder.
pub fn restrict_to_user(entry: &File, is_directory: bool) -> io::Result<()> {
    let user = user()?;
    let name = user.text()?;
    let inherited = if is_directory { "OICI" } else { "" };
    let rules = ["SY", "BA", name.as_str()].map(|who| format!("(A;{inherited};FA;;;{who})")).concat();
    let text: Vec<u16> = format!("O:{name}D:P{rules}").encode_utf16().chain([0]).collect();
    let mut descriptor: PSECURITY_DESCRIPTOR = null_mut();
    // SAFETY: the text ends in a NUL, and the descriptor written is this function's to free.
    let read = unsafe {
        ConvertStringSecurityDescriptorToSecurityDescriptorW(
            text.as_ptr(),
            SDDL_REVISION_1,
            &mut descriptor,
            null_mut(),
        )
    };
    if read == 0 {
        return Err(io::Error::last_os_error());
    }
    let _descriptor = Local(descriptor);
    let (mut owner, mut list): (PSID, *mut ACL) = (null_mut(), null_mut());
    let (mut present, mut defaulted) = (0, 0);
    // SAFETY: the descriptor is valid; the pointers written point inside it.
    let read = unsafe {
        GetSecurityDescriptorOwner(descriptor, &mut owner, &mut defaulted) != 0
            && GetSecurityDescriptorDacl(descriptor, &mut present, &mut list, &mut defaulted) != 0
    };
    if !read {
        return Err(io::Error::last_os_error());
    }
    let set = |what, owner: PSID, list: *const ACL| {
        // SAFETY: the handle is open through the call, and both pointers are valid while
        // `_descriptor` lives.
        let error =
            unsafe { SetSecurityInfo(entry.as_raw_handle(), SE_FILE_OBJECT, what, owner, null_mut(), list, null()) };
        if error == 0 { Ok(()) } else { Err(io::Error::from_raw_os_error(error as i32)) }
    };
    set(DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, null_mut(), list)?;
    // What an elevated process creates belongs to the administrators; without this, the same user
    // not elevated would find a file of someone else's.
    set(OWNER_SECURITY_INFORMATION, owner, null())
}

/// This process's user.
struct User(Vec<u64>);

impl User {
    fn sid(&self) -> PSID {
        // SAFETY: the buffer was filled with a `TOKEN_USER`, aligned as `u64`.
        unsafe { (*self.0.as_ptr().cast::<TOKEN_USER>()).User.Sid }
    }

    /// The identifier as access lists write it (`S-1-5-21-…`).
    fn text(&self) -> io::Result<String> {
        let mut text: *mut u16 = null_mut();
        // SAFETY: the identifier is valid, and the text written is this function's to free.
        if unsafe { ConvertSidToStringSidW(self.sid(), &mut text) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let _text = Local(text.cast());
        // SAFETY: the text ends in a NUL and is valid while `_text` lives.
        unsafe {
            let length = (0..).take_while(|index| *text.add(*index) != 0).count();
            Ok(String::from_utf16_lossy(std::slice::from_raw_parts(text, length)))
        }
    }
}

/// This process's user, which never changes while it runs.
fn user() -> io::Result<&'static User> {
    static USER: OnceLock<User> = OnceLock::new();
    if let Some(user) = USER.get() {
        return Ok(user);
    }
    let mut token: HANDLE = null_mut();
    // SAFETY: the handle written is closed below.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // An identifier takes at most 68 bytes beside the structure that points at it.
    let mut buffer = vec![0_u64; 32];
    let mut length = (buffer.len() * size_of::<u64>()) as u32;
    // SAFETY: the buffer has the length the call is told, and the token is open.
    let read = unsafe { GetTokenInformation(token, TokenUser, buffer.as_mut_ptr().cast(), length, &mut length) };
    let error = io::Error::last_os_error();
    // SAFETY: opened above and closed once.
    unsafe { CloseHandle(token) };
    if read == 0 {
        return Err(error);
    }
    // The identifier's pointer goes into the vector's own memory, which does not move with it.
    Ok(USER.get_or_init(|| User(buffer)))
}

/// Whether the identifier is this user's, the system's or the administrators'.
///
/// # Safety
/// `sid` is null or a valid identifier.
unsafe fn is_trusted(sid: PSID, user: &User) -> bool {
    // SAFETY: the caller's identifier is valid, and so is this user's.
    !sid.is_null()
        && unsafe {
            EqualSid(sid, user.sid()) != 0
                || IsWellKnownSid(sid, WinLocalSystemSid) != 0
                || IsWellKnownSid(sid, WinBuiltinAdministratorsSid) != 0
        }
}

/// Whether every rule of the list that gives access gives it to a trusted identifier.
///
/// # Safety
/// `list` is null or a valid access list.
unsafe fn only_trusted(list: *const ACL, user: &User) -> io::Result<bool> {
    // No list at all lets everyone in.
    // SAFETY: the caller's list is valid.
    let Some(header) = (unsafe { list.as_ref() }) else { return Ok(false) };
    for index in 0..u32::from(header.AceCount) {
        let mut rule: *mut core::ffi::c_void = null_mut();
        // SAFETY: the list is valid and the index is below its count.
        if unsafe { GetAce(list, index, &mut rule) } == 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: every rule starts with its header.
        let kind = unsafe { (*rule.cast::<ACE_HEADER>()).AceType };
        match kind {
            ACCESS_DENIED => {}
            ACCESS_ALLOWED => {
                // SAFETY: a rule of this type is an `ACCESS_ALLOWED_ACE`, whose identifier starts at
                // `SidStart`.
                let (mask, sid) = unsafe {
                    let rule = rule.cast::<ACCESS_ALLOWED_ACE>();
                    ((*rule).Mask, (&raw mut (*rule).SidStart).cast::<core::ffi::c_void>())
                };
                // The two that stand for whoever owns the entry, which is checked by itself.
                // SAFETY: the identifier is valid while the list is.
                let trusted = unsafe {
                    is_trusted(sid, user)
                        || IsWellKnownSid(sid, WinCreatorOwnerSid) != 0
                        || IsWellKnownSid(sid, WinCreatorOwnerRightsSid) != 0
                };
                if mask != 0 && !trusted {
                    return Ok(false);
                }
            }
            // A conditional rule may let anyone in.
            _ => return Ok(false),
        }
    }
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Private, and cut off from the rules of the folder it is in.
    const PRIVATE: Protection = Protection { owned_by_user: true, user_only: true, inherits: false };

    /// Lets every user of the computer read the entry.
    fn open_to_everyone(path: &Path) {
        let status = std::process::Command::new("icacls").arg(path).args(["/grant", "*S-1-1-0:R"]).output().unwrap();
        assert!(status.status.success(), "{status:?}");
    }

    #[test]
    fn a_new_private_file_is_only_the_users() {
        let root = tempfile::tempdir().unwrap();
        open_to_everyone(root.path());
        let path = root.path().join("token");
        drop(create_private_file(&path).unwrap());
        assert_eq!(protection(&open_entry(&path).unwrap()).unwrap(), PRIVATE);
        assert!(create_private_file(&path).is_err(), "an existing file is not taken over");
    }

    #[test]
    fn a_file_everyone_can_read_is_not_only_the_users() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("token");
        drop(create_private_file(&path).unwrap());
        open_to_everyone(&path);
        assert!(!protection(&open_entry(&path).unwrap()).unwrap().user_only);
    }

    #[test]
    fn what_is_created_in_a_private_folder_is_private() {
        let root = tempfile::tempdir().unwrap();
        let folder = root.path().join("runtime");
        std::fs::create_dir(&folder).unwrap();
        open_to_everyone(&folder);
        restrict_to_user(&open_entry(&folder).unwrap(), true).unwrap();
        let file = folder.join("plain");
        std::fs::write(&file, b"x").unwrap();
        assert_eq!(protection(&open_entry(&folder).unwrap()).unwrap(), PRIVATE);
        // The file follows the private folder.
        assert_eq!(protection(&open_entry(&file).unwrap()).unwrap(), Protection { inherits: true, ..PRIVATE });
    }
}
