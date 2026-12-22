//! What a Session hands back: screen, screenshot, Perception, waits, the screen reader, and its
//! long screen operations (streams and videos).

#[path = "../support/mod.rs"]
mod support;

mod helpers;
mod runtime_android_portability;
mod runtime_output_capability;
mod runtime_screen_reader_state;
mod runtime_stream_capability;
mod runtime_synchronization_capability;
mod screen_touch;
mod screen_video_termination;
mod screen_video_trace;
mod scroll_operation;
mod watch_screen_stream;
