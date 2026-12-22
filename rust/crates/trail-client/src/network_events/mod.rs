//! Live Network events of one capture.

mod network_event_socket;
mod network_event_stream;

pub use network_event_stream::{NetworkEventStream, NetworkEventStreamCloser};
#[cfg(test)]
use network_event_stream::open_with;

#[cfg(test)]
mod tests;
