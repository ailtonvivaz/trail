//! Fakes for the tests of this crate and of the crates built on it: a Session adapter driven by
//! hand, stage barriers, the conformance harness and handles closed on every exit path.

mod fake_screen_video_device;
mod fake_session_adapter;
mod fake_stage_barrier;
mod runtime_conformance_harness;
mod scoped_close;

pub use fake_screen_video_device::*;
pub use fake_session_adapter::*;
pub use fake_stage_barrier::*;
pub use runtime_conformance_harness::*;
pub use scoped_close::*;
pub use trail_base::testing::{FakeIdGenerator, FakeRuntimeClock};
