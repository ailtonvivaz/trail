//! Input and applications through the Runtime: ordering, receipts, selection, the application
//! context and what a physical device changes about a Session.

#[path = "../support/mod.rs"]
mod support;

mod application_capability;
mod application_context_teardown;
mod common;
mod keyboard_coverage;
mod live_input;
mod physical_device_runtime;
mod runtime_application_capability;
mod runtime_input_capability;
mod screen_reader_touch;
mod text_field_echo;
