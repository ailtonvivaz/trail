//! Every test file of `trail-android` in one program: each program links the whole crate again.

mod adb;
mod adb_device_tracker;
mod application_context_provider;
mod application_parser;
mod application_provider;
mod child_environment;
mod emulator;
mod log_follower;
mod microphone_channel;
mod process_exit_waiter;
mod screen_reader_touch_routing;
mod single_display;
mod synchronization_observation_gate;
mod talkback;
mod talkback_restore;
mod tooling;
