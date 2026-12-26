//! File URLs, settings dictionaries and error text.

use std::path::Path;

use objc2::Message;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_foundation::{NSDictionary, NSError, NSNumber, NSString, NSURL};

pub(crate) type Settings = NSDictionary<NSString, AnyObject>;

pub(crate) fn file_url(path: &Path) -> Retained<NSURL> {
    NSURL::fileURLWithPath(&NSString::from_str(&path.to_string_lossy()))
}

pub(crate) fn object<T: Message>(value: Retained<T>) -> Retained<AnyObject> {
    // SAFETY: every Objective-C object is an `AnyObject`.
    unsafe { Retained::cast_unchecked(value) }
}

pub(crate) fn number(value: i64) -> Retained<AnyObject> {
    object(NSNumber::new_i64(value))
}

pub(crate) fn float(value: f64) -> Retained<AnyObject> {
    object(NSNumber::new_f64(value))
}

pub(crate) fn boolean(value: bool) -> Retained<AnyObject> {
    object(NSNumber::new_bool(value))
}

pub(crate) fn settings(entries: &[(&NSString, Retained<AnyObject>)]) -> Retained<Settings> {
    let keys: Vec<&NSString> = entries.iter().map(|(key, _)| *key).collect();
    let values: Vec<&AnyObject> = entries.iter().map(|(_, value)| &**value).collect();
    NSDictionary::from_slices(&keys, &values)
}

/// A key the framework exports; absent only on a system without the framework.
pub(crate) fn key(constant: Option<&'static NSString>) -> Result<&'static NSString, String> {
    constant.ok_or_else(|| "a media framework constant is missing".to_owned())
}

pub(crate) fn error_text(error: Option<Retained<NSError>>) -> String {
    match error {
        Some(error) => format!("{} {}: {}", error.domain(), error.code(), error.localizedDescription()),
        None => "unknown error".to_owned(),
    }
}
