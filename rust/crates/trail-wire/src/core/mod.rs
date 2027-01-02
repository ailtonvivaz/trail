//! Devices, sessions, applications, the screen, input, waits and errors.

mod action_batch;
mod agent_screen_references;
mod applications;
mod devices;
mod errors;
mod input;
mod inputs;
mod instances;
mod mapping;
mod metadata;
mod pairing;
mod perception;
mod platform_setup;
mod protocol;
mod readiness;
mod scenario;
mod screen;
mod sessions;
mod simulator_profile;
mod tool_capabilities;
mod waits;

pub use action_batch::*;
pub use agent_screen_references::*;
pub use applications::*;
pub use devices::*;
pub use errors::*;
pub use input::{
    hardware_button, hardware_button_wire, input_action_request, input_action_response, typed_field_reading,
};
pub use inputs::*;
pub use instances::*;
pub use mapping::{device_platform, device_platform_wire, diagnostic, exact_int, exact_int64, wire_date};
pub use metadata::*;
pub use pairing::*;
pub use perception::{explicit_perception_snapshot, perception_snapshot, screen_reader_state};
pub use platform_setup::*;
pub use protocol::*;
pub use readiness::*;
pub use scenario::*;
pub use screen::*;
pub use sessions::*;
pub use simulator_profile::*;
pub use tool_capabilities::*;
pub use waits::{
    full_page_request, scroll_request, scroll_response, synchronization_wait_request, synchronization_wait_response,
};

#[cfg(test)]
mod tests;
