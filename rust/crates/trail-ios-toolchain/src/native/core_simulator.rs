use objc2::rc::Retained;
use objc2::runtime::{AnyObject, Bool};
use objc2::{msg_send, sel};
use objc2_foundation::{NSError, NSString};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use super::object::{PlatformObject, class_responds_to, error_domain, platform_class, pooled};
use crate::toolchain::IosSimulatorToolchain;

/// `SimDeviceState`: 0 creating, 1 shutdown, 2 booting, 3 booted, 4 shutting down.
pub const BOOTED_STATE: u64 = 3;

/// Resolves a `SimDevice` through the in-process CoreSimulator service context of one toolchain.
///
/// Requires [`super::IosSimulatorPrivateFrameworks`] to have loaded CoreSimulator. Failures that are
/// not about the device itself use `unavailable_code`, so each consumer keeps its public error
/// contract. It blocks on the CoreSimulator service.
pub fn resolve_simulator_device(
    udid: &str,
    toolchain: &IosSimulatorToolchain,
    require_booted: bool,
    unavailable_code: TrailErrorCode,
) -> TrailResult<PlatformObject> {
    pooled(|| {
        let device = default_device_set(toolchain, unavailable_code)?
            .array("availableDevices")
            .unwrap_or_default()
            .into_iter()
            .find(|device| device.uuid("UDID").as_deref() == Some(udid))
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::DeviceNotFound,
                    "The iOS Simulator was not found through CoreSimulator.",
                )
            })?;
        if require_booted && device.unsigned("state") != Some(BOOTED_STATE) {
            return Err(
                TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator is not booted.").retryable(true)
            );
        }
        Ok(device)
    })
}

/// CoreSimulator's live device set: its devices and their states follow the service.
pub fn default_device_set(
    toolchain: &IosSimulatorToolchain,
    unavailable_code: TrailErrorCode,
) -> TrailResult<PlatformObject> {
    let unavailable = |message: &str| TrailError::new(unavailable_code, message);
    pooled(|| {
        let class = platform_class(c"SimServiceContext")
            .ok_or_else(|| unavailable("CoreSimulator service context is unavailable."))?;
        if !class_responds_to(class, sel!(sharedServiceContextForDeveloperDir:error:)) {
            return Err(unavailable("CoreSimulator service context cannot be created."));
        }
        let directory = NSString::from_str(&toolchain.developer_directory.to_string_lossy());
        // SAFETY: the class answers the selector, checked above; it takes a string and an error
        // out-pointer and returns an autoreleased object or nil.
        let context: Result<Retained<AnyObject>, Retained<NSError>> =
            unsafe { msg_send![class, sharedServiceContextForDeveloperDir: &*directory, error: _] };
        let context = context
            .ok()
            .and_then(PlatformObject::from_any)
            .ok_or_else(|| unavailable("CoreSimulator service context failed to initialize."))?;
        if !context.responds_to(sel!(defaultDeviceSetWithError:)) {
            return Err(unavailable("CoreSimulator default device set is unavailable."));
        }
        // SAFETY: the object answers the selector, checked above; it takes an error out-pointer and
        // returns an autoreleased object or nil.
        let set: Result<Retained<AnyObject>, Retained<NSError>> =
            unsafe { msg_send![context.as_object(), defaultDeviceSetWithError: _] };
        set.ok()
            .and_then(PlatformObject::from_any)
            .ok_or_else(|| unavailable("CoreSimulator default device set is unavailable."))
    })
}

/// Posts one Darwin notification into the guest's notify namespace (`notifyutil -p`).
pub fn post_darwin_notification(name: &str, device: &PlatformObject) -> TrailResult<()> {
    if !device.responds_to(sel!(postDarwinNotification:error:)) {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "CoreSimulator does not expose guest notification posting.",
        ));
    }
    pooled(|| {
        let name = NSString::from_str(name);
        let mut error: Option<Retained<NSError>> = None;
        // SAFETY: the device answers the selector, checked above; it takes a string and an error
        // out-pointer and returns a BOOL.
        let posted: Bool = unsafe { msg_send![device.as_object(), postDarwinNotification: &*name, error: &mut error] };
        if posted.as_bool() {
            return Ok(());
        }
        Err(TrailError::new(TrailErrorCode::DeviceNotReady, "CoreSimulator could not post the guest notification.")
            .retryable(true)
            .detail("cause", error_domain(error.as_deref())))
    })
}
