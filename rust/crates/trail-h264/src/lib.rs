//! H.264 on Linux and Windows. Encoding for the Emulator's mirror and its recordings: what
//! the system brings (the GPU through VA-API on Linux, Media Foundation on Windows) when it works
//! there, OpenH264 on the processor otherwise. All take the same pictures, write the same colors (BT.709, limited range) and answer AVCC access units with the
//! `avcC` record a WebCodecs decoder takes. A Capture's exports decode and encode with OpenH264.
#![cfg(any(target_os = "linux", windows))]

mod color;
mod factory;
mod file;
mod file_picture;
#[cfg(windows)]
mod media_foundation;
mod open_h264;
mod picture;
mod scroll_search;
#[cfg(target_os = "linux")]
mod vaapi;
mod worker;

pub use factory::{H264Backend, SystemH264EncoderFactory};
pub use file::{DecodedPicture, EncodedPicture, H264FileDecoder, H264FileEncoder};
pub use file_picture::FilePicture;
