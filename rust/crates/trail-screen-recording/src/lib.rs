//! Screen video files. The device's encoded H.264 or HEVC pictures go into MP4 as they are: nothing
//! is decoded or encoded again.

#![forbid(unsafe_code)]

mod decoder_configuration;
mod encoded_screen_video_recorder;
mod encoded_screen_video_track;
mod mp4;
mod screen_video_sound_track;
mod sound_file;
mod text_file;
mod video_file;

pub use decoder_configuration::*;
pub use encoded_screen_video_recorder::*;
pub use encoded_screen_video_track::*;
pub use screen_video_sound_track::*;
pub use sound_file::{AacFile, Companion, join_sound, join_tracks};
pub use text_file::{TimedText, write_texts};
pub use video_file::{RecordedPicture, RecordedVideoFile};
