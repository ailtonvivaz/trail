//! Sound files decoded on any computer: what a device's microphone plays from a file a person or an
//! agent chose. WAV, FLAC, MP3, Ogg Vorbis and AAC (also in M4A and MP4), told apart by their
//! content.
#![forbid(unsafe_code)]

mod decode;
mod microphone_files;
mod resample;

pub use microphone_files::MicrophoneFiles;
