//! The parts of the daemon with their own state and rules, one per area.

pub(crate) mod action_batches;
pub(crate) mod camera;
pub(crate) mod captures;
pub(crate) mod crashes;
pub(crate) mod location;
pub(crate) mod microphone;
pub(crate) mod microphone_driver;
pub(crate) mod microphone_presets;
pub(crate) mod network_events;
pub(crate) mod network_traffic;
pub(crate) mod platform_setup;
pub(crate) mod scenario_runs;
pub(crate) mod session_companions;
pub(crate) mod simulator_profile;
pub(crate) mod sound_output;
