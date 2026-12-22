//! Where a video is still, and the clocks an edit of it keeps. All times are nanoseconds on the
//! video's clock.

mod sound_activity_meter;
mod still_stretches;
mod video_time_map;

pub use sound_activity_meter::*;
pub use still_stretches::*;
pub use video_time_map::*;
