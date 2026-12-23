//! H.264 encoding on Linux for the Emulator's mirror and its recordings: the GPU through VA-API
//! when the computer has a driver for it, OpenH264 on the processor otherwise. Both take the same
//! pictures, write the same colors (BT.709, limited range) and answer AVCC access units with the
//! `avcC` record a WebCodecs decoder takes.
#![cfg(target_os = "linux")]

mod color;
mod factory;
mod open_h264;
mod picture;
mod vaapi;
mod worker;

pub use factory::{H264Backend, LinuxH264EncoderFactory};
