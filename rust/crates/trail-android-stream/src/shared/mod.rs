//! What both Android producers share: the producer seam, the geometry rules, the hub and its
//! mailboxes.

mod android_bounded_screen_stream_mailbox;
mod android_screen_stream_hub;
mod android_screen_stream_source;
mod android_screen_video_recording;
mod android_stream_geometry;
mod android_stream_source_callbacks;
mod screen_audio;
mod screen_stream_watchdog;

pub use android_bounded_screen_stream_mailbox::*;
pub use android_screen_stream_hub::*;
pub use android_screen_stream_source::*;
pub use android_screen_video_recording::*;
pub use android_stream_geometry::*;
pub use android_stream_source_callbacks::*;
pub use screen_audio::*;
pub use screen_stream_watchdog::*;
