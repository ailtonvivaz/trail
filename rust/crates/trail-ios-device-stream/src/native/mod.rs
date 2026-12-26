//! The only code here that talks to Apple's frameworks, behind a safe interface.
#![allow(unsafe_code)]

mod callback_target;
mod camera;
mod core_media_io;
mod hevc_format;
mod serial_queue;

pub(crate) use callback_target::*;
pub(crate) use camera::*;
pub(crate) use core_media_io::*;
pub(crate) use hevc_format::*;
pub(crate) use serial_queue::*;

#[cfg(test)]
pub(crate) mod hevc_test_encoder;
