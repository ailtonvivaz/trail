//! The physical device's side: the scrcpy server, its protocol and sockets, and input through its
//! control channel.

mod android_h264_annex_b_converter;
mod android_scrcpy_audio_source;
mod android_scrcpy_dependencies;
mod android_scrcpy_input_driver;
mod android_scrcpy_parser;
mod android_scrcpy_process;
mod android_scrcpy_protocol;
mod android_scrcpy_screen_stream_source;
mod android_scrcpy_server_artifact;
mod android_scrcpy_source_error;
mod android_scrcpy_source_resources;
mod android_scrcpy_tunnel;
mod android_scrcpy_uhid_keyboard;
mod android_scrcpy_uhid_touch_screen;
mod android_screenshot_visual_sampler;
mod android_stream_process;

pub use android_h264_annex_b_converter::*;
pub use android_scrcpy_audio_source::*;
pub use android_scrcpy_dependencies::*;
pub use android_scrcpy_input_driver::*;
pub use android_scrcpy_parser::*;
pub use android_scrcpy_process::*;
pub use android_scrcpy_protocol::*;
pub use android_scrcpy_screen_stream_source::*;
pub use android_scrcpy_server_artifact::*;
pub use android_scrcpy_source_error::*;
pub use android_scrcpy_source_resources::*;
pub use android_scrcpy_tunnel::*;
pub use android_scrcpy_uhid_keyboard::*;
pub use android_scrcpy_uhid_touch_screen::*;
pub use android_screenshot_visual_sampler::*;
pub use android_stream_process::*;
