//! COM on a thread.
#![allow(unsafe_code)]

use std::io;
use std::marker::PhantomData;
use std::ptr::null;

use windows_sys::Win32::System::Com::{COINIT_MULTITHREADED, CoInitializeEx, CoUninitialize};

/// This thread in COM's multithreaded apartment, until it is dropped. What was made in it must be
/// dropped before.
pub struct ComApartment {
    /// Left on the thread that entered.
    _thread: PhantomData<*const ()>,
}

impl ComApartment {
    pub fn enter() -> io::Result<Self> {
        // SAFETY: takes no pointer; a success is balanced when this value is dropped.
        let result = unsafe { CoInitializeEx(null(), COINIT_MULTITHREADED as u32) };
        if result < 0 { Err(io::Error::from_raw_os_error(result)) } else { Ok(Self { _thread: PhantomData }) }
    }
}

impl Drop for ComApartment {
    fn drop(&mut self) {
        // SAFETY: balances the call that made this value, on the same thread: it cannot leave it.
        unsafe { CoUninitialize() };
    }
}
