//! XPC objects, owned and typed.

use std::ffi::{CStr, CString, c_char, c_void};
use std::fmt;
use std::ptr::{NonNull, addr_of};

pub(super) type RawXpc = *mut c_void;

/// `XPC_ARRAY_APPEND`.
const ARRAY_APPEND: usize = usize::MAX;

unsafe extern "C" {
    static _xpc_type_dictionary: u8;
    static _xpc_type_array: u8;
    static _xpc_type_string: u8;
    static _xpc_type_bool: u8;
    static _xpc_type_int64: u8;
    static _xpc_type_uint64: u8;
    static _xpc_type_double: u8;
    static _xpc_type_uuid: u8;
    static _xpc_type_data: u8;
    static _xpc_type_error: u8;
    static _xpc_type_connection: u8;

    fn xpc_retain(object: RawXpc) -> RawXpc;
    fn xpc_release(object: RawXpc);
    fn xpc_get_type(object: RawXpc) -> *const c_void;

    fn xpc_dictionary_create(keys: *const *const c_char, values: *const RawXpc, count: usize) -> RawXpc;
    fn xpc_dictionary_create_reply(original: RawXpc) -> RawXpc;
    fn xpc_dictionary_set_value(dictionary: RawXpc, key: *const c_char, value: RawXpc);
    fn xpc_dictionary_get_value(dictionary: RawXpc, key: *const c_char) -> RawXpc;
    fn xpc_dictionary_get_count(dictionary: RawXpc) -> usize;

    fn xpc_array_create(objects: *const RawXpc, count: usize) -> RawXpc;
    fn xpc_array_set_value(array: RawXpc, index: usize, value: RawXpc);
    fn xpc_array_get_count(array: RawXpc) -> usize;
    fn xpc_array_get_value(array: RawXpc, index: usize) -> RawXpc;

    fn xpc_string_create(string: *const c_char) -> RawXpc;
    fn xpc_string_get_string_ptr(string: RawXpc) -> *const c_char;
    fn xpc_int64_create(value: i64) -> RawXpc;
    fn xpc_int64_get_value(object: RawXpc) -> i64;
    fn xpc_uint64_create(value: u64) -> RawXpc;
    fn xpc_uint64_get_value(object: RawXpc) -> u64;
    fn xpc_bool_create(value: bool) -> RawXpc;
    fn xpc_bool_get_value(object: RawXpc) -> bool;
    fn xpc_double_create(value: f64) -> RawXpc;
    fn xpc_double_get_value(object: RawXpc) -> f64;
    fn xpc_uuid_create(uuid: *const u8) -> RawXpc;
    fn xpc_uuid_get_bytes(object: RawXpc) -> *const u8;
    fn xpc_data_create(bytes: *const c_void, length: usize) -> RawXpc;
    fn xpc_data_get_bytes_ptr(object: RawXpc) -> *const c_void;
    fn xpc_data_get_length(object: RawXpc) -> usize;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum XpcType {
    Dictionary,
    Array,
    String,
    Bool,
    Int64,
    Uint64,
    Double,
    Uuid,
    Data,
    Error,
    Connection,
    Other,
}

/// One retained XPC object. Its contents never change once wrapped: a dictionary is filled
/// through [`XpcDictionary`], which owns it alone until it is built.
pub struct XpcObject(NonNull<c_void>);

// SAFETY: XPC retain and release are atomic and a wrapped object is never mutated.
unsafe impl Send for XpcObject {}
// SAFETY: as above.
unsafe impl Sync for XpcObject {}

impl Clone for XpcObject {
    fn clone(&self) -> Self {
        // SAFETY: the pointer is a live object this value holds a reference to.
        unsafe { xpc_retain(self.raw()) };
        Self(self.0)
    }
}

impl Drop for XpcObject {
    fn drop(&mut self) {
        // SAFETY: gives back the one reference this value holds.
        unsafe { xpc_release(self.raw()) }
    }
}

impl fmt::Debug for XpcObject {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "XpcObject({:?})", self.kind())
    }
}

/// Text up to its first NUL, which is all a C string carries.
fn c_text(text: &str) -> CString {
    CString::new(text.split('\0').next().unwrap_or_default()).unwrap_or_default()
}

impl XpcObject {
    /// Takes over the +1 reference of a create function; `None` for null.
    ///
    /// # Safety
    /// `raw` is null or an XPC object whose one reference the caller gives away.
    pub(super) unsafe fn owned(raw: RawXpc) -> Option<Self> {
        NonNull::new(raw).map(Self)
    }

    /// Retains a borrowed object; `None` for null.
    ///
    /// # Safety
    /// `raw` is null or a live XPC object.
    pub(super) unsafe fn retained(raw: RawXpc) -> Option<Self> {
        let pointer = NonNull::new(raw)?;
        // SAFETY: the object is live, as the caller says.
        unsafe { xpc_retain(raw) };
        Some(Self(pointer))
    }

    pub(super) fn raw(&self) -> RawXpc {
        self.0.as_ptr()
    }

    fn created(raw: RawXpc) -> Self {
        // SAFETY: only called with the result of a create function; XPC aborts rather than
        // returning null for these.
        unsafe { Self::owned(raw) }.expect("libxpc created an object")
    }

    pub fn string(text: &str) -> Self {
        let text = c_text(text);
        // SAFETY: a valid C string, copied by the call.
        Self::created(unsafe { xpc_string_create(text.as_ptr()) })
    }

    pub fn int64(value: i64) -> Self {
        // SAFETY: takes a plain value.
        Self::created(unsafe { xpc_int64_create(value) })
    }

    pub fn uint64(value: u64) -> Self {
        // SAFETY: takes a plain value.
        Self::created(unsafe { xpc_uint64_create(value) })
    }

    pub fn boolean(value: bool) -> Self {
        // SAFETY: takes a plain value; the result is a retainable singleton.
        Self::created(unsafe { xpc_bool_create(value) })
    }

    pub fn double(value: f64) -> Self {
        // SAFETY: takes a plain value.
        Self::created(unsafe { xpc_double_create(value) })
    }

    pub fn uuid(bytes: &[u8; 16]) -> Self {
        // SAFETY: sixteen readable bytes, copied by the call.
        Self::created(unsafe { xpc_uuid_create(bytes.as_ptr()) })
    }

    pub fn data(bytes: &[u8]) -> Self {
        // SAFETY: the pointer and length describe `bytes`, copied by the call.
        Self::created(unsafe { xpc_data_create(bytes.as_ptr().cast(), bytes.len()) })
    }

    pub fn array(values: impl IntoIterator<Item = XpcObject>) -> Self {
        // SAFETY: an empty array takes no objects.
        let array = Self::created(unsafe { xpc_array_create(std::ptr::null(), 0) });
        for value in values {
            // SAFETY: both objects are live and the array is still owned only here; appending
            // retains the value.
            unsafe { xpc_array_set_value(array.raw(), ARRAY_APPEND, value.raw()) };
        }
        array
    }

    pub fn dictionary<'a>(fields: impl IntoIterator<Item = (&'a str, XpcObject)>) -> Self {
        let mut dictionary = XpcDictionary::new();
        for (key, value) in fields {
            dictionary.set(key, value);
        }
        dictionary.build()
    }

    pub fn kind(&self) -> XpcType {
        // SAFETY: the object is live.
        let kind = unsafe { xpc_get_type(self.raw()) };
        let known = [
            (addr_of!(_xpc_type_dictionary), XpcType::Dictionary),
            (addr_of!(_xpc_type_array), XpcType::Array),
            (addr_of!(_xpc_type_string), XpcType::String),
            (addr_of!(_xpc_type_bool), XpcType::Bool),
            (addr_of!(_xpc_type_int64), XpcType::Int64),
            (addr_of!(_xpc_type_uint64), XpcType::Uint64),
            (addr_of!(_xpc_type_double), XpcType::Double),
            (addr_of!(_xpc_type_uuid), XpcType::Uuid),
            (addr_of!(_xpc_type_data), XpcType::Data),
            (addr_of!(_xpc_type_error), XpcType::Error),
            (addr_of!(_xpc_type_connection), XpcType::Connection),
        ];
        known.iter().find(|(address, _)| address.cast::<c_void>() == kind).map_or(XpcType::Other, |(_, known)| *known)
    }

    pub fn as_string(&self) -> Option<String> {
        if self.kind() != XpcType::String {
            return None;
        }
        // SAFETY: a string object; its pointer lives as long as the object and is copied here.
        unsafe {
            let pointer = xpc_string_get_string_ptr(self.raw());
            (!pointer.is_null()).then(|| CStr::from_ptr(pointer).to_string_lossy().into_owned())
        }
    }

    pub fn as_int64(&self) -> Option<i64> {
        // SAFETY: the type is checked.
        (self.kind() == XpcType::Int64).then(|| unsafe { xpc_int64_get_value(self.raw()) })
    }

    pub fn as_uint64(&self) -> Option<u64> {
        // SAFETY: the type is checked.
        (self.kind() == XpcType::Uint64).then(|| unsafe { xpc_uint64_get_value(self.raw()) })
    }

    pub fn as_bool(&self) -> Option<bool> {
        // SAFETY: the type is checked.
        (self.kind() == XpcType::Bool).then(|| unsafe { xpc_bool_get_value(self.raw()) })
    }

    pub fn as_double(&self) -> Option<f64> {
        // SAFETY: the type is checked.
        (self.kind() == XpcType::Double).then(|| unsafe { xpc_double_get_value(self.raw()) })
    }

    pub fn as_uuid(&self) -> Option<[u8; 16]> {
        if self.kind() != XpcType::Uuid {
            return None;
        }
        // SAFETY: a UUID object holds sixteen bytes, copied here.
        unsafe {
            let pointer = xpc_uuid_get_bytes(self.raw());
            (!pointer.is_null()).then(|| pointer.cast::<[u8; 16]>().read_unaligned())
        }
    }

    pub fn as_data(&self) -> Option<Vec<u8>> {
        if self.kind() != XpcType::Data {
            return None;
        }
        // SAFETY: a data object; pointer and length describe bytes that live as long as it and
        // are copied here.
        unsafe {
            let pointer = xpc_data_get_bytes_ptr(self.raw());
            let length = xpc_data_get_length(self.raw());
            if pointer.is_null() || length == 0 {
                return Some(Vec::new());
            }
            Some(std::slice::from_raw_parts(pointer.cast::<u8>(), length).to_vec())
        }
    }

    pub fn as_array(&self) -> Option<Vec<XpcObject>> {
        if self.kind() != XpcType::Array {
            return None;
        }
        // SAFETY: an array object; every index below its count holds a live object.
        unsafe {
            let count = xpc_array_get_count(self.raw());
            Some((0..count).filter_map(|index| Self::retained(xpc_array_get_value(self.raw(), index))).collect())
        }
    }

    /// The value of `key`, when this is a dictionary that has it.
    pub fn get(&self, key: &str) -> Option<XpcObject> {
        if self.kind() != XpcType::Dictionary {
            return None;
        }
        let key = c_text(key);
        // SAFETY: a dictionary object and a C string; the borrowed value is retained at once.
        unsafe { Self::retained(xpc_dictionary_get_value(self.raw(), key.as_ptr())) }
    }

    /// The number of entries of a dictionary; zero for anything else.
    pub fn entry_count(&self) -> usize {
        if self.kind() != XpcType::Dictionary {
            return 0;
        }
        // SAFETY: a dictionary object.
        unsafe { xpc_dictionary_get_count(self.raw()) }
    }
}

/// A dictionary being filled, owned by nobody else until it is built.
pub struct XpcDictionary(XpcObject);

impl XpcDictionary {
    pub fn new() -> Self {
        // SAFETY: an empty dictionary takes no keys or values.
        Self(XpcObject::created(unsafe { xpc_dictionary_create(std::ptr::null(), std::ptr::null(), 0) }))
    }

    /// The reply to a received message; `None` when it expects none.
    pub(super) fn reply_to(message: &XpcObject) -> Option<Self> {
        if message.kind() != XpcType::Dictionary {
            return None;
        }
        // SAFETY: a dictionary object; the result is null or a new +1 dictionary.
        unsafe { XpcObject::owned(xpc_dictionary_create_reply(message.raw())) }.map(Self)
    }

    pub fn set(&mut self, key: &str, value: XpcObject) -> &mut Self {
        let key = c_text(key);
        // SAFETY: this value owns the dictionary alone; the key is copied and the value retained.
        unsafe { xpc_dictionary_set_value(self.0.raw(), key.as_ptr(), value.raw()) };
        self
    }

    pub fn build(self) -> XpcObject {
        self.0
    }
}

impl Default for XpcDictionary {
    fn default() -> Self {
        Self::new()
    }
}
