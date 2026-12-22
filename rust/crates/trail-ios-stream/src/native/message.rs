//! Messages to CoreSimulator's and SimulatorKit's objects, many of which are proxies that forward
//! what their class does not declare. They go straight through `objc_msgSend`, which forwards.

use std::ffi::c_void;
use std::sync::OnceLock;

use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Bool, Sel};

/// The address of `objc_msgSend`, which callers cast to the signature of the method they send.
pub fn message_send() -> Option<*const c_void> {
    static ADDRESS: OnceLock<usize> = OnceLock::new();
    let address = *ADDRESS.get_or_init(|| {
        // SAFETY: the name is a C string and the default scope holds the Objective-C runtime.
        unsafe { libc::dlsym(libc::RTLD_DEFAULT, c"objc_msgSend".as_ptr()) as usize }
    });
    (address != 0).then_some(address as *const c_void)
}

pub fn responds(object: &AnyObject, selector: Sel) -> bool {
    let Some(send) = message_send() else { return false };
    // SAFETY: every object answers `respondsToSelector:`, which takes a selector and returns BOOL.
    let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel, Sel) -> Bool = unsafe { std::mem::transmute(send) };
    // SAFETY: `object` is a live object.
    unsafe { send(object, objc2::sel!(respondsToSelector:), selector) }.as_bool()
}

pub fn class_responds(class: &AnyClass, selector: Sel) -> bool {
    let object: *const AnyClass = class;
    // SAFETY: a class is itself an object that answers `respondsToSelector:`.
    responds(unsafe { &*object.cast::<AnyObject>() }, selector)
}

/// Sends a selector without arguments that returns an object. `None` for nil. The caller checked
/// that the object answers it.
pub fn get(object: &AnyObject, selector: Sel) -> Option<Retained<AnyObject>> {
    let send = message_send()?;
    // SAFETY: the signature is that of an argumentless getter of an object.
    let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel) -> *mut AnyObject =
        unsafe { std::mem::transmute(send) };
    // SAFETY: `object` is live and answers the selector; the result is nil or a live object.
    unsafe { Retained::retain(send(object, selector)) }
}

/// Sends a selector with one object argument that returns nothing.
pub fn send_object(object: &AnyObject, selector: Sel, argument: *const c_void) {
    let Some(send) = message_send() else { return };
    // SAFETY: the signature is that of a method taking one object and returning nothing.
    let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel, *const c_void) = unsafe { std::mem::transmute(send) };
    // SAFETY: `object` is live and answers the selector, checked by the caller.
    unsafe { send(object, selector, argument) };
}

/// Sends a selector without arguments that returns nothing.
pub fn send(object: &AnyObject, selector: Sel) {
    let Some(send) = message_send() else { return };
    // SAFETY: the signature is that of an argumentless method returning nothing.
    let send: unsafe extern "C-unwind" fn(*const AnyObject, Sel) = unsafe { std::mem::transmute(send) };
    // SAFETY: `object` is live and answers the selector, checked by the caller.
    unsafe { send(object, selector) };
}

/// `-description`, for values whose class is not known.
pub fn describe(object: &AnyObject) -> Option<String> {
    let description = get(object, objc2::sel!(description))?;
    description.downcast_ref::<objc2_foundation::NSString>().map(objc2_foundation::NSString::to_string)
}
