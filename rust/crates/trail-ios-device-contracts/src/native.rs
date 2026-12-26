//! The only code of this crate that talks to Apple's frameworks, behind a safe interface.
#![allow(unsafe_code)]

use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject};
use objc2_foundation::NSString;
use trail_ios_toolchain::native::pooled;

#[link(name = "UniformTypeIdentifiers", kind = "framework")]
unsafe extern "C" {}

/// The description of the uniform type tagged with `product_type` as a device model code; `None`
/// when the type is unknown to this system.
pub(crate) fn device_model_description(product_type: &str) -> Option<String> {
    pooled(|| {
        let class = AnyClass::get(c"UTType")?;
        let tag = NSString::from_str(product_type);
        let tag_class = NSString::from_str("com.apple.device-model-code");
        let supertype: Option<&AnyObject> = None;
        // SAFETY: `+[UTType typeWithTag:tagClass:conformingToType:]` takes two strings and a
        // nullable type and returns an autoreleased type or nil.
        let kind: Option<Retained<AnyObject>> =
            unsafe { msg_send![class, typeWithTag: &*tag, tagClass: &*tag_class, conformingToType: supertype] };
        let kind = kind?;
        // SAFETY: `-[UTType isDynamic]` takes nothing and returns a `BOOL`.
        let dynamic: bool = unsafe { msg_send![&*kind, isDynamic] };
        if dynamic {
            return None;
        }
        // SAFETY: `-[UTType localizedDescription]` takes nothing and returns a string or nil.
        let description: Option<Retained<NSString>> = unsafe { msg_send![&*kind, localizedDescription] };
        description.map(|description| description.to_string()).filter(|description| !description.is_empty())
    })
}
