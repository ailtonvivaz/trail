//! Hardware H.264 encoding on a Mac: session configuration (low-latency rate control with a
//! compatible fallback), exactly-once completion of every accepted frame, and AVCC payloads with the
//! `avcC` record a WebCodecs decoder takes. On other hosts the factory reports that nothing encodes.

mod h264_avcc;
#[cfg(target_os = "macos")]
mod h264_compression_session;
#[cfg(target_os = "macos")]
mod native;
mod pending_frames;
mod session_selector;
mod video_toolbox_h264_encoder;

pub use h264_avcc::*;
pub use pending_frames::*;
pub use session_selector::*;
pub use video_toolbox_h264_encoder::*;
