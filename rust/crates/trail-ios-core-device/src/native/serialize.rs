//! IOKit's binary serialization (`OSSerializeBinary`) of a flat dictionary.

use std::ffi::c_void;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{class, msg_send};
use objc2_foundation::{NSNumber, NSString};
use trail_ios_toolchain::native::pooled;

/// `kIOCFSerializeToBinary`.
const SERIALIZE_TO_BINARY: usize = 1;

#[link(name = "IOKit", kind = "framework")]
unsafe extern "C" {
    fn IOCFSerialize(object: *const c_void, options: usize) -> *const c_void;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFDataGetBytePtr(data: *const c_void) -> *const u8;
    fn CFDataGetLength(data: *const c_void) -> isize;
    fn CFRelease(object: *const c_void);
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum SerializableValue<'a> {
    Text(&'a str),
    Number(f64),
}

/// The serialized dictionary of `entries`, set in order. It is a CF dictionary, so the serialized
/// key order (CF hash order) is the same on every call. `None` when IOKit refuses it.
pub fn serialize_binary(entries: &[(&str, SerializableValue<'_>)]) -> Option<Vec<u8>> {
    pooled(|| {
        // SAFETY: `+new` of `NSMutableDictionary` returns an owned dictionary.
        let dictionary: Retained<AnyObject> = unsafe { msg_send![class!(NSMutableDictionary), new] };
        for (key, value) in entries {
            let key = NSString::from_str(key);
            let value: Retained<AnyObject> = match value {
                SerializableValue::Text(text) => NSString::from_str(text).into(),
                SerializableValue::Number(number) => NSNumber::new_f64(*number).into(),
            };
            // SAFETY: a mutable dictionary, an object and a key that conforms to `NSCopying`.
            let () = unsafe { msg_send![&*dictionary, setObject: &*value, forKey: &*key] };
        }
        // SAFETY: the dictionary is toll-free bridged to a `CFDictionary` of property list values.
        // The result is null or an owned `CFData`, whose bytes are copied before it is released.
        unsafe {
            let data = IOCFSerialize(Retained::as_ptr(&dictionary).cast(), SERIALIZE_TO_BINARY);
            if data.is_null() {
                return None;
            }
            let length = usize::try_from(CFDataGetLength(data)).unwrap_or(0);
            let bytes = std::slice::from_raw_parts(CFDataGetBytePtr(data), length).to_vec();
            CFRelease(data);
            Some(bytes)
        }
    })
}
