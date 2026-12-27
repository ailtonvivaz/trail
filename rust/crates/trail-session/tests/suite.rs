//! Every test file of `trail-session` in one program: each program links the whole crate again.

mod support;

#[path = "devices/main.rs"]
mod devices;
#[path = "input_apps/main.rs"]
mod input_apps;
#[path = "lifecycle/main.rs"]
mod lifecycle;
#[path = "output/main.rs"]
mod output;
#[path = "plan/main.rs"]
mod plan;
#[path = "session/main.rs"]
mod session;
