//! Waiting for the screen: what to wait for, how reads compare and when a wait ends.

mod element_target_resolver;
mod element_wait;
mod element_wait_engine;
mod scroll_engine;
mod semantic_fingerprint;
mod semantic_transition_shape;
mod synchronization_engine;
mod synchronization_models;

pub use element_target_resolver::*;
pub use element_wait::*;
pub use element_wait_engine::*;
pub use scroll_engine::*;
pub use semantic_fingerprint::*;
pub use semantic_transition_shape::*;
pub use synchronization_engine::{ObservationSet, SignalWait, SynchronizationEngine};
pub use synchronization_models::*;
