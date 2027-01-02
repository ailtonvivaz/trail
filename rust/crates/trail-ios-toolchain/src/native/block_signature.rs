//! The signatures of the blocks handed to Apple's frameworks.
//!
//! The objects a simulator's display and audio ports answer with are proxies of another process:
//! a call with a block whose signature is not declared raises an exception that ends this process.

use std::ffi::{CStr, c_int};
use std::marker::PhantomData;

use block2::ManualBlockEncoding;
use objc2::encode::RefEncode;

/// Nothing in, nothing out.
pub struct EmptyBlock;

/// One object in, nothing out.
pub struct ObjectBlock<T>(PhantomData<T>);

/// A C `int` in, nothing out.
pub struct IntBlock;

/// Two objects in, nothing out.
pub struct TwoObjectsBlock<T, U>(PhantomData<(T, U)>);

/// An unsigned integer and an object in, nothing out.
pub struct IntegerAndObjectBlock<T>(PhantomData<T>);

/// One object in and one out.
pub struct ObjectToObjectBlock<T, U>(PhantomData<(T, U)>);

// SAFETY: the text is the signature of these arguments and this return, which a debug build checks.
unsafe impl ManualBlockEncoding for EmptyBlock {
    type Arguments = ();
    type Return = ();
    const ENCODING_CSTR: &'static CStr = c"v8@?0";
}

// SAFETY: as above.
unsafe impl<T: RefEncode + 'static> ManualBlockEncoding for ObjectBlock<T> {
    type Arguments = (*mut T,);
    type Return = ();
    const ENCODING_CSTR: &'static CStr = c"v16@?0@8";
}

// SAFETY: as above.
unsafe impl ManualBlockEncoding for IntBlock {
    type Arguments = (c_int,);
    type Return = ();
    const ENCODING_CSTR: &'static CStr = c"v12@?0i8";
}

// SAFETY: as above.
unsafe impl<T: RefEncode + 'static, U: RefEncode + 'static> ManualBlockEncoding for TwoObjectsBlock<T, U> {
    type Arguments = (*mut T, *mut U);
    type Return = ();
    const ENCODING_CSTR: &'static CStr = c"v24@?0@8@16";
}

// SAFETY: as above.
unsafe impl<T: RefEncode + 'static> ManualBlockEncoding for IntegerAndObjectBlock<T> {
    type Arguments = (usize, *mut T);
    type Return = ();
    const ENCODING_CSTR: &'static CStr = c"v24@?0Q8@16";
}

// SAFETY: as above.
unsafe impl<T: RefEncode + 'static, U: RefEncode + 'static> ManualBlockEncoding for ObjectToObjectBlock<T, U> {
    type Arguments = (*mut T,);
    type Return = *mut U;
    const ENCODING_CSTR: &'static CStr = c"@16@?0@8";
}

#[cfg(test)]
mod tests {
    use block2::RcBlock;
    use objc2::runtime::AnyObject;

    use super::*;

    /// Making a block compares its text with the signature of its arguments, in a debug build.
    #[test]
    fn every_signature_is_the_one_of_its_arguments() {
        type Object = *mut AnyObject;
        let _: RcBlock<dyn Fn()> = RcBlock::with_encoding::<_, _, _, EmptyBlock>(|| {});
        let _: RcBlock<dyn Fn(Object)> = RcBlock::with_encoding::<_, _, _, ObjectBlock<AnyObject>>(|_: Object| {});
        let _: RcBlock<dyn Fn(c_int)> = RcBlock::with_encoding::<_, _, _, IntBlock>(|_: c_int| {});
        let _: RcBlock<dyn Fn(Object, Object)> =
            RcBlock::with_encoding::<_, _, _, TwoObjectsBlock<AnyObject, AnyObject>>(|_: Object, _: Object| {});
        let _: RcBlock<dyn Fn(usize, Object)> =
            RcBlock::with_encoding::<_, _, _, IntegerAndObjectBlock<AnyObject>>(|_: usize, _: Object| {});
        let _: RcBlock<dyn Fn(Object) -> Object> =
            RcBlock::with_encoding::<_, _, _, ObjectToObjectBlock<AnyObject, AnyObject>>(|object: Object| object);
    }
}
