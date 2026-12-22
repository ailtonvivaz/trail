use std::ffi::CStr;

use objc2::msg_send;
use objc2::rc::{Retained, autoreleasepool};
use objc2::runtime::{AnyClass, AnyObject, NSObjectProtocol, Sel};
use objc2_foundation::{NSArray, NSDictionary, NSError, NSNumber, NSObject, NSString, NSUUID, NSValue};

/// An object of one of Apple's private frameworks, read by key.
///
/// CoreSimulator's and SimulatorKit's objects are used from any thread by Apple's own tools, which
/// is what makes this `Send` and `Sync`. Never put a view or any main-thread object in it.
#[derive(Debug, Clone)]
pub struct PlatformObject(Retained<NSObject>);

// SAFETY: see the type's documentation; retain and release are atomic.
unsafe impl Send for PlatformObject {}
// SAFETY: as above.
unsafe impl Sync for PlatformObject {}

impl PlatformObject {
    pub fn new(object: Retained<NSObject>) -> Self {
        Self(object)
    }

    /// `None` when the object is not an `NSObject` (a bare `NSProxy`).
    pub fn from_any(object: Retained<AnyObject>) -> Option<Self> {
        object.downcast::<NSObject>().ok().map(Self)
    }

    pub fn as_object(&self) -> &NSObject {
        &self.0
    }

    pub fn responds_to(&self, selector: Sel) -> bool {
        self.0.respondsToSelector(selector)
    }

    /// `valueForKey:`, for a key the object declares. A class that has no such key answers `None`
    /// instead of raising.
    pub fn value(&self, key: &str) -> Option<Self> {
        let selector = std::ffi::CString::new(key).ok()?;
        if !self.responds_to(Sel::register(&selector)) {
            return None;
        }
        pooled(|| {
            let key = NSString::from_str(key);
            // SAFETY: the object answers the key's getter, checked above, and `valueForKey:` boxes
            // whatever that getter returns into an object.
            let value: Option<Retained<AnyObject>> = unsafe { msg_send![&*self.0, valueForKey: &*key] };
            value.and_then(Self::from_any)
        })
    }

    pub fn string(&self, key: &str) -> Option<String> {
        self.value(key)?.as_string()
    }

    pub fn unsigned(&self, key: &str) -> Option<u64> {
        self.value(key)?.0.downcast::<NSNumber>().ok().map(|number| number.as_u64())
    }

    /// The canonical upper-case text of a UUID value.
    pub fn uuid(&self, key: &str) -> Option<String> {
        self.value(key)?.0.downcast::<NSUUID>().ok().map(|uuid| uuid.UUIDString().to_string())
    }

    pub fn array(&self, key: &str) -> Option<Vec<Self>> {
        self.value(key)?.as_array()
    }

    /// The object itself as text, when it is a string.
    pub fn as_string(&self) -> Option<String> {
        self.0.downcast_ref::<NSString>().map(NSString::to_string)
    }

    pub fn as_f64(&self) -> Option<f64> {
        self.0.downcast_ref::<NSNumber>().map(NSNumber::as_f64)
    }

    pub fn as_bool(&self) -> Option<bool> {
        self.0.downcast_ref::<NSNumber>().map(NSNumber::as_bool)
    }

    /// Width and height of a boxed size.
    pub fn as_size(&self) -> Option<(f64, f64)> {
        self.0.downcast_ref::<NSValue>()?.get_size().map(|size| (size.width, size.height))
    }

    pub fn as_array(&self) -> Option<Vec<Self>> {
        let array = self.0.downcast_ref::<NSArray>()?;
        Some(array.to_vec().into_iter().filter_map(Self::from_any).collect())
    }

    pub fn is_dictionary(&self) -> bool {
        self.0.downcast_ref::<NSDictionary>().is_some()
    }

    /// The value of a text key of a dictionary.
    pub fn entry(&self, key: &str) -> Option<Self> {
        let dictionary = self.0.downcast_ref::<NSDictionary>()?;
        dictionary.objectForKey(&NSString::from_str(key)).and_then(Self::from_any)
    }
}

/// Runs `body` in an autorelease pool of its own. A worker thread of the async runtime has none, so
/// without this every autoreleased object would live as long as the thread.
pub fn pooled<R>(body: impl FnOnce() -> R) -> R {
    autoreleasepool(|_| body())
}

/// A class by name, once the framework that has it is loaded.
pub fn platform_class(name: &CStr) -> Option<&'static AnyClass> {
    AnyClass::get(name)
}

/// The domain of a failure, which is safe to show; its description can name paths.
pub fn error_domain(error: Option<&NSError>) -> String {
    error.map_or_else(|| "unknown".to_owned(), |error| error.domain().to_string())
}

/// Whether `class` answers the class method `selector`.
pub(crate) fn class_responds_to(class: &AnyClass, selector: Sel) -> bool {
    // SAFETY: every class that inherits from `NSObject` answers `respondsToSelector:`, and the ones
    // asked here do.
    unsafe { msg_send![class, respondsToSelector: selector] }
}
