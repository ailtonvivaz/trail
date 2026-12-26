//! Messages to private classes, sent through the method's implementation: their type encodings
//! are Apple's to change and are not declared anywhere.

use std::ffi::c_void;
use std::mem::transmute;

use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Imp, NSObjectProtocol as _, Sel};
use objc2_foundation::NSObject;
use trail_base::TrailResult;

use crate::errors::selector_unavailable;

unsafe extern "C" {
    fn class_getMethodImplementation(class: *const AnyClass, selector: Sel) -> Option<Imp>;
}

/// The implementation `object` runs for `selector`; `None` when it does not answer it.
pub(super) fn implementation(object: &NSObject, selector: Sel) -> Option<*const c_void> {
    if !object.respondsToSelector(selector) {
        return None;
    }
    let object: &AnyObject = object;
    // SAFETY: the class is the live class of a live object.
    unsafe { class_getMethodImplementation(object.class(), selector) }.map(|imp| imp as *const c_void)
}

/// [`implementation`], or the error that names the selector.
pub(super) fn required(object: &NSObject, selector: Sel) -> TrailResult<*const c_void> {
    implementation(object, selector).ok_or_else(|| selector_unavailable(&selector.name().to_string_lossy()))
}

/// The implementation of a class method.
pub(super) fn class_implementation(class: &AnyClass, selector: Sel) -> Option<*const c_void> {
    class.class_method(selector)?;
    // SAFETY: a metaclass is a class; the method exists, checked above.
    unsafe { class_getMethodImplementation(class.metaclass(), selector) }.map(|imp| imp as *const c_void)
}

/// An object a method returned without transferring ownership, kept.
///
/// # Safety
/// `object` is null or a live object.
pub(super) unsafe fn keep(object: *mut AnyObject) -> Option<Retained<NSObject>> {
    // SAFETY: the caller's contract.
    unsafe { Retained::retain(object) }?.downcast::<NSObject>().ok()
}

/// `-[object selector]` returning an object; `None` when unanswered or nil.
pub(super) fn get_object(object: &NSObject, selector: Sel) -> Option<Retained<NSObject>> {
    let imp = implementation(object, selector)?;
    // SAFETY: the method takes no argument and returns an object, which is kept at once.
    unsafe {
        let function: unsafe extern "C" fn(*const NSObject, Sel) -> *mut AnyObject = transmute(imp);
        keep(function(object, selector))
    }
}

/// `-[object selector:argument]` returning an object; `None` when unanswered or nil.
pub(super) fn get_object_with(object: &NSObject, selector: Sel, argument: &AnyObject) -> Option<Retained<NSObject>> {
    let imp = implementation(object, selector)?;
    // SAFETY: the method takes one object and returns an object, which is kept at once.
    unsafe {
        let function: unsafe extern "C" fn(*const NSObject, Sel, *const AnyObject) -> *mut AnyObject = transmute(imp);
        keep(function(object, selector, argument))
    }
}

/// `-[object selector:argument]` returning nothing.
pub(super) fn send_object(object: &NSObject, selector: Sel, argument: &AnyObject) -> TrailResult<()> {
    let imp = required(object, selector)?;
    // SAFETY: the method takes one object and returns nothing.
    unsafe {
        let function: unsafe extern "C" fn(*const NSObject, Sel, *const AnyObject) = transmute(imp);
        function(object, selector, argument);
    }
    Ok(())
}
