//! An owning wrapper around `xpc_object_t`.

#[cfg(test)]
use std::ffi::CStr;
use std::ffi::{CString, c_char, c_void};
use std::ptr::NonNull;

pub(super) type RawXpc = *mut c_void;

unsafe extern "C" {
    static _xpc_type_dictionary: c_void;
    static _xpc_type_array: c_void;
    static _xpc_type_error: c_void;
    static _xpc_type_double: c_void;
    static _xpc_type_uint64: c_void;
    static _xpc_type_int64: c_void;
    static _xpc_error_connection_invalid: c_void;

    fn xpc_retain(object: RawXpc) -> RawXpc;
    fn xpc_release(object: RawXpc);
    fn xpc_get_type(object: RawXpc) -> *const c_void;
    fn xpc_dictionary_create(keys: *const *const c_char, values: *const RawXpc, count: usize) -> RawXpc;
    fn xpc_dictionary_set_value(dictionary: RawXpc, key: *const c_char, value: RawXpc);
    fn xpc_dictionary_set_bool(dictionary: RawXpc, key: *const c_char, value: bool);
    fn xpc_dictionary_set_double(dictionary: RawXpc, key: *const c_char, value: f64);
    fn xpc_dictionary_set_uint64(dictionary: RawXpc, key: *const c_char, value: u64);
    fn xpc_dictionary_set_string(dictionary: RawXpc, key: *const c_char, value: *const c_char);
    fn xpc_dictionary_set_data(dictionary: RawXpc, key: *const c_char, bytes: *const c_void, length: usize);
    fn xpc_dictionary_get_value(dictionary: RawXpc, key: *const c_char) -> RawXpc;
    #[cfg(test)]
    fn xpc_array_create(objects: *const RawXpc, count: usize) -> RawXpc;
    #[cfg(test)]
    fn xpc_array_append_value(array: RawXpc, value: RawXpc);
    fn xpc_array_get_count(array: RawXpc) -> usize;
    fn xpc_array_get_value(array: RawXpc, index: usize) -> RawXpc;
    fn xpc_uint64_get_value(object: RawXpc) -> u64;
    fn xpc_int64_get_value(object: RawXpc) -> i64;
    #[cfg(test)]
    fn xpc_double_get_value(object: RawXpc) -> f64;
    #[cfg(test)]
    fn xpc_bool_get_value(object: RawXpc) -> bool;
    #[cfg(test)]
    fn xpc_string_get_string_ptr(object: RawXpc) -> *const c_char;
    #[cfg(test)]
    fn xpc_data_get_bytes_ptr(object: RawXpc) -> *const c_void;
    #[cfg(test)]
    fn xpc_data_get_length(object: RawXpc) -> usize;
}

/// One retained XPC object.
pub(crate) struct XpcObject(NonNull<c_void>);

// SAFETY: XPC objects are retained and released atomically and may be read from any thread. This
// wrapper only mutates a container while its creator still holds the one reference to it.
unsafe impl Send for XpcObject {}
// SAFETY: as above.
unsafe impl Sync for XpcObject {}

impl Drop for XpcObject {
    fn drop(&mut self) {
        // SAFETY: the wrapper owns one reference.
        unsafe { xpc_release(self.0.as_ptr()) }
    }
}

impl Clone for XpcObject {
    fn clone(&self) -> Self {
        // SAFETY: the object is alive; the clone owns the reference taken here.
        unsafe { xpc_retain(self.0.as_ptr()) };
        Self(self.0)
    }
}

fn key(text: &str) -> CString {
    // Keys and string values are Trail's own constants; one with a NUL would be cut there.
    CString::new(text.split('\0').next().unwrap_or_default()).unwrap_or_default()
}

impl XpcObject {
    /// Takes over one reference. `None` for null.
    ///
    /// # Safety
    /// `raw` is null or an XPC object the caller owns a reference to.
    pub(super) unsafe fn owned(raw: RawXpc) -> Option<Self> {
        NonNull::new(raw).map(Self)
    }

    /// Takes a reference of its own to a borrowed object.
    ///
    /// # Safety
    /// `raw` is null or a live XPC object.
    pub(super) unsafe fn borrowed(raw: RawXpc) -> Option<Self> {
        let raw = NonNull::new(raw)?;
        // SAFETY: the object is alive per this function's contract.
        unsafe { xpc_retain(raw.as_ptr()) };
        Some(Self(raw))
    }

    pub(super) fn raw(&self) -> RawXpc {
        self.0.as_ptr()
    }

    pub(crate) fn dictionary() -> Self {
        // SAFETY: an empty dictionary takes no keys or values; creation returns +1.
        let raw = unsafe { xpc_dictionary_create(std::ptr::null(), std::ptr::null(), 0) };
        // SAFETY: libxpc aborts rather than return null here.
        Self(unsafe { NonNull::new_unchecked(raw) })
    }

    #[cfg(test)]
    pub(crate) fn array(values: &[Self]) -> Self {
        // SAFETY: an empty array takes no objects; creation returns +1 and never null.
        let array = Self(unsafe { NonNull::new_unchecked(xpc_array_create(std::ptr::null(), 0)) });
        for value in values {
            // SAFETY: both objects are alive; the array retains the value.
            unsafe { xpc_array_append_value(array.raw(), value.raw()) };
        }
        array
    }

    pub(crate) fn set_value(&mut self, name: &str, value: Self) {
        // SAFETY: both objects are alive and the key is a C string; the dictionary retains the value.
        unsafe { xpc_dictionary_set_value(self.raw(), key(name).as_ptr(), value.raw()) }
    }

    pub(crate) fn set_bool(&mut self, name: &str, value: bool) {
        // SAFETY: a live dictionary and a C string key.
        unsafe { xpc_dictionary_set_bool(self.raw(), key(name).as_ptr(), value) }
    }

    pub(crate) fn set_double(&mut self, name: &str, value: f64) {
        // SAFETY: a live dictionary and a C string key.
        unsafe { xpc_dictionary_set_double(self.raw(), key(name).as_ptr(), value) }
    }

    pub(crate) fn set_uint64(&mut self, name: &str, value: u64) {
        // SAFETY: a live dictionary and a C string key.
        unsafe { xpc_dictionary_set_uint64(self.raw(), key(name).as_ptr(), value) }
    }

    pub(crate) fn set_string(&mut self, name: &str, value: &str) {
        // SAFETY: a live dictionary and two C strings, both copied by the call.
        unsafe { xpc_dictionary_set_string(self.raw(), key(name).as_ptr(), key(value).as_ptr()) }
    }

    pub(crate) fn set_data(&mut self, name: &str, value: &[u8]) {
        // SAFETY: the bytes are valid for their length and copied by the call.
        unsafe { xpc_dictionary_set_data(self.raw(), key(name).as_ptr(), value.as_ptr().cast(), value.len()) }
    }

    fn has_type(&self, expected: *const c_void) -> bool {
        // SAFETY: the object is alive.
        unsafe { xpc_get_type(self.raw()) == expected }
    }

    pub(crate) fn is_dictionary(&self) -> bool {
        self.has_type(&raw const _xpc_type_dictionary)
    }

    pub(crate) fn is_array(&self) -> bool {
        self.has_type(&raw const _xpc_type_array)
    }

    pub(crate) fn is_error(&self) -> bool {
        self.has_type(&raw const _xpc_type_error)
    }

    pub(super) fn is_connection_invalid(&self) -> bool {
        std::ptr::eq(self.raw().cast_const(), &raw const _xpc_error_connection_invalid)
    }

    /// The value under `name`; `None` when this is no dictionary or has no such key.
    pub(crate) fn get(&self, name: &str) -> Option<Self> {
        if !self.is_dictionary() {
            return None;
        }
        // SAFETY: a live dictionary and a C string key; the result is borrowed and retained here.
        unsafe { Self::borrowed(xpc_dictionary_get_value(self.raw(), key(name).as_ptr())) }
    }

    /// The elements of an array; empty for any other type.
    pub(crate) fn elements(&self) -> impl ExactSizeIterator<Item = Self> + '_ {
        // SAFETY: the object is alive and an array when counted.
        let count = if self.is_array() { unsafe { xpc_array_get_count(self.raw()) } } else { 0 };
        (0..count).map(|index| {
            // SAFETY: the index is inside the array, whose element is never null.
            unsafe { Self::borrowed(xpc_array_get_value(self.raw(), index)) }.unwrap_or_else(Self::dictionary)
        })
    }

    /// A `uint64`, or an `int64` that is not negative.
    pub(crate) fn unsigned(&self) -> Option<u64> {
        if self.has_type(&raw const _xpc_type_uint64) {
            // SAFETY: the type was checked.
            return Some(unsafe { xpc_uint64_get_value(self.raw()) });
        }
        if self.has_type(&raw const _xpc_type_int64) {
            // SAFETY: the type was checked.
            return u64::try_from(unsafe { xpc_int64_get_value(self.raw()) }).ok();
        }
        None
    }
}

#[cfg(test)]
impl XpcObject {
    pub(crate) fn is_double(&self) -> bool {
        self.has_type(&raw const _xpc_type_double)
    }

    pub(crate) fn double(&self) -> f64 {
        // SAFETY: the object is alive; another type reads as zero.
        unsafe { xpc_double_get_value(self.raw()) }
    }

    pub(crate) fn boolean(&self) -> bool {
        // SAFETY: the object is alive; another type reads as false.
        unsafe { xpc_bool_get_value(self.raw()) }
    }

    pub(crate) fn string(&self) -> String {
        // SAFETY: the object is a string in the tests that call this; its pointer lives as long.
        unsafe { CStr::from_ptr(xpc_string_get_string_ptr(self.raw())) }.to_string_lossy().into_owned()
    }

    pub(crate) fn data(&self) -> Vec<u8> {
        // SAFETY: the object is data in the tests that call this; pointer and length match.
        unsafe {
            std::slice::from_raw_parts(xpc_data_get_bytes_ptr(self.raw()).cast(), xpc_data_get_length(self.raw()))
                .to_vec()
        }
    }
}
