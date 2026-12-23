//! H.264 encoding on Linux and Windows for the Emulator's mirror and its recordings: what
//! the system brings (the GPU through VA-API on Linux, Media Foundation on Windows) when it works
//! there, OpenH264 on the processor otherwise. All take the same pictures, write the same colors (BT.709, limited range) and answer AVCC access units with the
//! `avcC` record a WebCodecs decoder takes.
#![cfg(any(target_os = "linux", windows))]

mod color;
mod factory;
#[cfg(windows)]
mod media_foundation;
mod open_h264;
mod picture;
#[cfg(target_os = "linux")]
mod vaapi;
mod worker;

pub use factory::{H264Backend, SystemH264EncoderFactory};
