//! The sound of a video: the AAC file a screen recording writes next to its pictures, and
//! where a recorded video stood still and silent.
//!
//! Every Apple framework stays inside `native`, and `portable` stands in for it elsewhere; the rest
//! of the crate deals in samples, frames and nanoseconds.

#[cfg(not(target_os = "macos"))]
mod edited_sound;
mod encoded_sound_meter;
#[cfg(target_os = "macos")]
mod native;
#[cfg(not(target_os = "macos"))]
#[path = "portable/mod.rs"]
mod native;
mod screen_audio_block;
mod screen_audio_losses;
mod screen_audio_pipeline;
mod screen_audio_queue;
mod screen_audio_timing;
mod screen_audio_writer;
mod video_file_stillness;
mod video_picture_comparison;

#[cfg(not(target_os = "macos"))]
pub use edited_sound::*;
pub use encoded_sound_meter::*;
#[cfg(target_os = "macos")]
pub use native::same_pictures;
pub use screen_audio_block::*;
pub use screen_audio_losses::*;
pub use screen_audio_timing::*;
pub use screen_audio_writer::*;
pub use video_file_stillness::*;
pub use video_picture_comparison::*;

static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Media, "recording");
