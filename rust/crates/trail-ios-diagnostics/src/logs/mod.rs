//! The unified log of a Simulator: a finite read and a live follow.

mod application_image;
mod follow_subscription;
mod launchctl;
mod line_framer;
mod log_follower;
mod logs_tool_provider;

pub use application_image::ApplicationImage;
pub use launchctl::application_process_id;
pub use log_follower::{
    IosSimulatorLogFollowing, IosSimulatorLogSourceEvent, LogFollowSourceDropReason, SubprocessIosSimulatorLogFollower,
};

pub(crate) static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "logs");
