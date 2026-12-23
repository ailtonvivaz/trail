//! The vocabulary every Trail crate shares: the error, device identity, the injected clock,
//! deadlines, ids, change signals, streams, owned tasks and optional capabilities. Nothing here knows a platform, a
//! device or the wire.

#![forbid(unsafe_code)]

mod backoff;
mod capability;
mod change_signal;
mod clock;
mod deadline;
mod decimal;
mod device_id;
mod error;
mod ids;
pub mod stream;
pub mod task;
#[cfg(any(test, feature = "testing"))]
pub mod testing;
mod this_host;

pub use backoff::RetryBackoff;
pub use capability::{Capabilities, CapabilityRequest, capability_of};
pub use change_signal::{ChangeSignal, ending_after_first, merged_signals};
pub use clock::{ContinuousRuntimeClock, RuntimeClock, SharedClock, monotonic_deadline};
pub use deadline::{RuntimeDeadlineOutcome, runtime_deadline, with_runtime_deadline};
pub use decimal::shortest_decimal;
pub use device_id::{DeviceEnvironment, DeviceId, DeviceNamespace, DevicePlatform};
pub use error::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
pub use ids::{RuntimeIdGenerator, SharedIdGenerator, UuidRuntimeIdGenerator};
pub use stream::{
    Buffering, EventSender, EventStream, Termination, ThrowingEventSender, ThrowingEventStream, Yielded, event_stream,
    throwing_event_stream,
};
pub use task::{OnDrop, OwnedTask, run_to_completion};
pub use this_host::{HOST_LABEL, THE_HOST, THIS_HOST};
