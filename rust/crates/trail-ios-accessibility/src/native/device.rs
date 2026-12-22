//! The CoreSimulator device behind a UDID, and the accessibility settings it holds on the host.

use std::mem::transmute;
use std::path::Path;

use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool, Sel};
use objc2::sel;
use objc2_foundation::{NSError, NSObject, NSString};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::{BOOTED_STATE, PlatformObject, platform_class, pooled};

use super::runtime::{class_implementation, keep, required};
use crate::errors::{native_failure, selector_unavailable, unavailable};

/// The booted `SimDevice` with this UDID. Requires CoreSimulator to be loaded. It blocks on the
/// CoreSimulator service.
pub(crate) fn resolve_booted_device(udid: &str, developer_directory: &Path) -> TrailResult<PlatformObject> {
    pooled(|| {
        let class = platform_class(c"SimServiceContext").ok_or_else(|| {
            unavailable(
                "CoreSimulator did not expose SimServiceContext.",
                "ios_accessibility_core_simulator_unavailable",
                Vec::new(),
            )
        })?;
        let shared = sel!(sharedServiceContextForDeveloperDir:error:);
        if class_implementation(class, shared).is_none() {
            return Err(selector_unavailable("sharedServiceContextForDeveloperDir:error:"));
        }
        let directory = NSString::from_str(&developer_directory.to_string_lossy());
        // SAFETY: the class answers the selector, checked above; it takes a string and an error
        // out-pointer and returns an autoreleased object or nil.
        let context: Result<Retained<AnyObject>, Retained<NSError>> =
            unsafe { msg_send![class, sharedServiceContextForDeveloperDir: &*directory, error: _] };
        let context =
            context.map_err(|error| native_failure(Some(description(&error)), "resolve CoreSimulator context"))?;
        let context =
            PlatformObject::from_any(context).ok_or_else(|| native_failure(None, "resolve CoreSimulator context"))?;

        if !context.responds_to(sel!(defaultDeviceSetWithError:)) {
            return Err(selector_unavailable("defaultDeviceSetWithError:"));
        }
        // SAFETY: the object answers the selector, checked above; it takes an error out-pointer
        // and returns an autoreleased object or nil.
        let set: Result<Retained<AnyObject>, Retained<NSError>> =
            unsafe { msg_send![context.as_object(), defaultDeviceSetWithError: _] };
        let set = set.map_err(|error| native_failure(Some(description(&error)), "resolve CoreSimulator device set"))?;
        let set =
            PlatformObject::from_any(set).ok_or_else(|| native_failure(None, "resolve CoreSimulator device set"))?;
        let devices = set.array("devices").or_else(|| set.array("availableDevices")).unwrap_or_default();
        let device = devices
            .into_iter()
            .find(|device| device.uuid("UDID").is_some_and(|found| found.eq_ignore_ascii_case(udid)))
            .ok_or_else(|| {
                TrailError::new(TrailErrorCode::DeviceNotFound, "The iOS Simulator accessibility device was not found.")
            })?;
        if device.unsigned("state") != Some(BOOTED_STATE) {
            return Err(TrailError::new(
                TrailErrorCode::DeviceNotReady,
                "The iOS Simulator must already be booted for accessibility inspection.",
            )
            .retryable(true));
        }
        Ok(device)
    })
}

fn description(error: &NSError) -> String {
    error.localizedDescription().to_string()
}

/// A setting the device answers as an `NSInteger`.
pub(crate) fn integer_setting(device: &PlatformObject, selector: Sel) -> TrailResult<i64> {
    let object: &NSObject = device.as_object();
    let imp = required(object, selector)?;
    // SAFETY: the method takes no argument and returns an integer.
    Ok(pooled(|| unsafe {
        let function: unsafe extern "C" fn(*const NSObject, Sel) -> i64 = transmute(imp);
        function(object, selector)
    }))
}

/// Why the device refused a setting change; `None` when it did not say.
pub(crate) type SettingRefusal = Option<String>;

/// Calls `-[device selector:value error:]`.
fn change_setting(
    device: &PlatformObject,
    selector: Sel,
    call: impl FnOnce(*const std::ffi::c_void, &NSObject, Sel, *mut *mut NSError) -> Bool,
) -> TrailResult<Result<(), SettingRefusal>> {
    let object: &NSObject = device.as_object();
    let imp = required(object, selector)?;
    Ok(pooled(|| {
        let mut error: *mut NSError = std::ptr::null_mut();
        if call(imp, object, selector, &mut error).as_bool() {
            return Ok(());
        }
        // SAFETY: a refused change leaves nil or an autoreleased error, read inside this pool.
        let error = unsafe { keep(error.cast()) };
        Err(error.and_then(|error| error.downcast::<NSError>().ok()).map(|error| description(&error)))
    }))
}

pub(crate) fn set_integer_setting(
    device: &PlatformObject,
    selector: Sel,
    value: i64,
) -> TrailResult<Result<(), SettingRefusal>> {
    change_setting(device, selector, |imp, object, selector, error| {
        // SAFETY: the method takes an integer and an error out-pointer and returns a BOOL.
        unsafe {
            let function: unsafe extern "C" fn(*const NSObject, Sel, i64, *mut *mut NSError) -> Bool = transmute(imp);
            function(object, selector, value, error)
        }
    })
}

pub(crate) fn set_boolean_setting(
    device: &PlatformObject,
    selector: Sel,
    value: bool,
) -> TrailResult<Result<(), SettingRefusal>> {
    change_setting(device, selector, |imp, object, selector, error| {
        // SAFETY: the method takes a BOOL and an error out-pointer and returns a BOOL.
        unsafe {
            let function: unsafe extern "C" fn(*const NSObject, Sel, Bool, *mut *mut NSError) -> Bool = transmute(imp);
            function(object, selector, Bool::new(value), error)
        }
    })
}
