use std::ffi::c_void;

unsafe extern "C" {
    fn CC_MD5(data: *const c_void, length: u32, digest: *mut u8) -> *mut u8;
}

/// The MD5 digest React Native names its AsyncStorage value files by. Not for security.
pub fn md5(data: &[u8]) -> [u8; 16] {
    let mut digest = [0_u8; 16];
    let length = u32::try_from(data.len()).unwrap_or(u32::MAX);
    // SAFETY: `data` has at least `length` bytes and `digest` has the 16 the function writes.
    unsafe { CC_MD5(data.as_ptr().cast(), length, digest.as_mut_ptr()) };
    digest
}
