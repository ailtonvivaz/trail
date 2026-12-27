//! Every test file of `trail-daemon-application` in one program: each program links the whole crate again.

mod camera_controller;
mod daemon_application;
mod delete_device;
mod device_driver_presence;
mod device_signals;
mod host_readiness;
mod known_devices;
mod location_trips;
mod microphone;
mod network_traffic;
mod observation_signals;
mod platform_setup;
#[path = "screen_streams/main.rs"]
mod screen_streams;
