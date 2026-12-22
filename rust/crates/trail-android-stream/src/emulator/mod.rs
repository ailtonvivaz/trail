//! The Emulator's side: its gRPC frames, encoded on the host, and its sound.

mod android_display_rotation_signal;
mod android_emulator_audio_source;
mod android_emulator_frame_converter;
mod android_emulator_screen_stream_source;
mod android_host_frame_capture;
mod h264_encoder;
#[cfg(test)]
mod test_picture;

pub use android_display_rotation_signal::*;
pub use android_emulator_audio_source::*;
pub use android_emulator_frame_converter::*;
pub use android_emulator_screen_stream_source::*;
pub use android_host_frame_capture::*;
pub use h264_encoder::*;
