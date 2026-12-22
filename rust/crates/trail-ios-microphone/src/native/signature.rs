//! Code signatures, through the Security framework.

use std::ffi::c_void;
use std::io;
use std::path::Path;
use std::ptr::NonNull;

use objc2_core_foundation::{CFDictionary, CFRetained, CFString, CFType, CFURL};

const CHECK_ALL_ARCHITECTURES: u32 = 1 << 0;
const CHECK_NESTED_CODE: u32 = 1 << 3;
const STRICT_VALIDATE: u32 = 1 << 4;
const SIGNING_INFORMATION: u32 = 1 << 1;

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    static kSecCodeInfoTeamIdentifier: &'static CFString;

    fn SecStaticCodeCreateWithPath(path: &CFURL, flags: u32, code: &mut *mut CFType) -> i32;
    fn SecRequirementCreateWithString(text: &CFString, flags: u32, requirement: &mut *mut CFType) -> i32;
    fn SecStaticCodeCheckValidity(code: &CFType, flags: u32, requirement: Option<&CFType>) -> i32;
    fn SecCodeCopySelf(flags: u32, code: &mut *mut CFType) -> i32;
    fn SecCodeCopyStaticCode(code: &CFType, flags: u32, static_code: &mut *mut CFType) -> i32;
    fn SecCodeCopySigningInformation(code: &CFType, flags: u32, information: &mut *mut CFDictionary) -> i32;
}

/// Takes the reference a successful Security "Create" or "Copy" call hands over.
fn owned<T: objc2_core_foundation::Type>(status: i32, value: *mut T) -> io::Result<CFRetained<T>> {
    match NonNull::new(value) {
        // SAFETY: the call succeeded, so the caller owns one reference to the object.
        Some(value) if status == 0 => Ok(unsafe { CFRetained::from_raw(value) }),
        _ => Err(status_error(status)),
    }
}

fn status_error(status: i32) -> io::Error {
    io::Error::other(format!("OSStatus {status}"))
}

pub(crate) fn verify_signature(bundle: &Path) -> io::Result<()> {
    let url = CFURL::from_directory_path(bundle).ok_or_else(|| io::Error::other("not a path"))?;
    let mut code = std::ptr::null_mut();
    // SAFETY: the URL lives through the call and the out pointer receives one reference.
    let status = unsafe { SecStaticCodeCreateWithPath(&url, 0, &mut code) };
    let code = owned(status, code)?;
    let requirement = match current_team_identifier() {
        Some(team) => {
            let text =
                CFString::from_str(&format!("anchor apple generic and certificate leaf[subject.OU] = \"{team}\""));
            let mut requirement = std::ptr::null_mut();
            // SAFETY: the text lives through the call and the out pointer receives one reference.
            let status = unsafe { SecRequirementCreateWithString(&text, 0, &mut requirement) };
            Some(owned(status, requirement)?)
        }
        None => None,
    };
    let flags = STRICT_VALIDATE | CHECK_ALL_ARCHITECTURES | CHECK_NESTED_CODE;
    // SAFETY: both objects are alive, and a null requirement asks only for a valid signature.
    let status = unsafe { SecStaticCodeCheckValidity(&code, flags, requirement.as_deref()) };
    if status == 0 { Ok(()) } else { Err(status_error(status)) }
}

/// The team that signed this process; none for an ad-hoc or unsigned build.
fn current_team_identifier() -> Option<String> {
    let mut code = std::ptr::null_mut();
    // SAFETY: the out pointer receives one reference.
    let status = unsafe { SecCodeCopySelf(0, &mut code) };
    let code = owned(status, code).ok()?;
    let mut static_code = std::ptr::null_mut();
    // SAFETY: the code is alive and the out pointer receives one reference.
    let status = unsafe { SecCodeCopyStaticCode(&code, 0, &mut static_code) };
    let static_code = owned(status, static_code).ok()?;
    let mut information = std::ptr::null_mut();
    // SAFETY: the code is alive and the out pointer receives one dictionary reference.
    let status = unsafe { SecCodeCopySigningInformation(&static_code, SIGNING_INFORMATION, &mut information) };
    let information = owned(status, information).ok()?;
    // SAFETY: the constant is a CFString the framework owns for the life of the process.
    let key: *const CFString = unsafe { kSecCodeInfoTeamIdentifier };
    // SAFETY: the dictionary is alive and its keys are CFStrings.
    let value = unsafe { information.value(key.cast::<c_void>()) };
    let value = NonNull::new(value.cast_mut().cast::<CFType>())?;
    // SAFETY: a value of the dictionary is a CF object that lives as long as the dictionary.
    unsafe { value.as_ref() }.downcast_ref::<CFString>().map(CFString::to_string)
}
