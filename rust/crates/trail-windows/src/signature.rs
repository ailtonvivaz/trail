//! Who signed a file, once Windows has checked the signature.
#![allow(unsafe_code)]

use std::ffi::c_void;
use std::io;
use std::mem::{size_of, zeroed};
use std::os::windows::ffi::OsStrExt;
use std::path::Path;
use std::ptr::{null, null_mut};

use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
use windows_sys::Win32::Security::Cryptography::{CERT_CONTEXT, CERT_NAME_ATTR_TYPE, CertGetNameStringW};
use windows_sys::Win32::Security::WinTrust::{
    WINTRUST_ACTION_GENERIC_VERIFY_V2, WINTRUST_DATA, WINTRUST_FILE_INFO, WTD_CHOICE_FILE, WTD_REVOKE_NONE,
    WTD_STATEACTION_CLOSE, WTD_STATEACTION_VERIFY, WTD_UI_NONE, WTHelperGetProvCertFromChain,
    WTHelperGetProvSignerFromChain, WTHelperProvDataFromStateData, WinVerifyTrust,
};
use windows_sys::core::s;

/// The organization in the certificate that signed `path`. An error when the file has no signature,
/// was changed after it, or its certificate does not lead to an authority this Windows trusts.
pub fn signing_organization(path: &Path) -> io::Result<String> {
    let path: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
    // SAFETY: the structures are plain integers and pointers, for which zero is a value.
    let (mut file, mut data): (WINTRUST_FILE_INFO, WINTRUST_DATA) = unsafe { (zeroed(), zeroed()) };
    file.cbStruct = size_of::<WINTRUST_FILE_INFO>() as u32;
    file.pcwszFilePath = path.as_ptr();
    data.cbStruct = size_of::<WINTRUST_DATA>() as u32;
    data.dwUIChoice = WTD_UI_NONE;
    data.fdwRevocationChecks = WTD_REVOKE_NONE;
    data.dwUnionChoice = WTD_CHOICE_FILE;
    data.Anonymous.pFile = &mut file;
    data.dwStateAction = WTD_STATEACTION_VERIFY;
    let mut action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    // SAFETY: no window is shown; the structures and the path they point to outlive both calls, and
    // what the first one opened is read before the second closes it.
    unsafe {
        let status = WinVerifyTrust(INVALID_HANDLE_VALUE, &mut action, (&raw mut data).cast::<c_void>());
        let organization = if status == 0 { signer(&data) } else { Err(io::Error::from_raw_os_error(status)) };
        data.dwStateAction = WTD_STATEACTION_CLOSE;
        WinVerifyTrust(INVALID_HANDLE_VALUE, &mut action, (&raw mut data).cast::<c_void>());
        organization
    }
}

/// # Safety
/// `data` holds the state of a check that succeeded and is still open.
unsafe fn signer(data: &WINTRUST_DATA) -> io::Result<String> {
    // SAFETY: each pointer comes from the one before and is used only when it is not null.
    let certificate = unsafe {
        let provider = WTHelperProvDataFromStateData(data.hWVTStateData);
        let signer = if provider.is_null() { null_mut() } else { WTHelperGetProvSignerFromChain(provider, 0, 0, 0) };
        let entry = if signer.is_null() { null_mut() } else { WTHelperGetProvCertFromChain(signer, 0) };
        if entry.is_null() { null() } else { (*entry).pCert }
    };
    if certificate.is_null() {
        return Err(io::Error::other("the signature names no certificate"));
    }
    // SAFETY: the certificate belongs to the check, which is still open.
    unsafe { organization(certificate) }
}

/// # Safety
/// `certificate` is valid.
unsafe fn organization(certificate: *const CERT_CONTEXT) -> io::Result<String> {
    // szOID_ORGANIZATION_NAME.
    let attribute = s!("2.5.4.10");
    let mut text = [0u16; 256];
    // SAFETY: the certificate is valid, the attribute ends in zero and the buffer has the length it says.
    let length = unsafe {
        CertGetNameStringW(certificate, CERT_NAME_ATTR_TYPE, 0, attribute.cast(), text.as_mut_ptr(), text.len() as u32)
    };
    // The length counts the zero at the end; one is an empty name.
    if length <= 1 {
        return Err(io::Error::other("the signature names no organization"));
    }
    Ok(String::from_utf16_lossy(&text[..length as usize - 1]))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Signed in the file itself, unlike most of what comes with Windows.
    fn signed() -> std::path::PathBuf {
        Path::new(&std::env::var_os("SystemRoot").unwrap()).join("explorer.exe")
    }

    #[test]
    fn a_signed_file_names_who_signed_it() {
        assert_eq!(signing_organization(&signed()).unwrap(), "Microsoft Corporation");
    }

    #[test]
    fn a_file_changed_after_it_was_signed_or_never_signed_names_nobody() {
        let folder = tempfile::tempdir().unwrap();
        let mut bytes = std::fs::read(signed()).unwrap();
        let middle = bytes.len() / 2;
        bytes[middle] ^= 1;
        let changed = folder.path().join("changed.exe");
        std::fs::write(&changed, bytes).unwrap();
        signing_organization(&changed).unwrap_err();
        let plain = folder.path().join("plain.exe");
        std::fs::write(&plain, b"MZ").unwrap();
        signing_organization(&plain).unwrap_err();
    }
}
