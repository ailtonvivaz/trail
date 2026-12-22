//! The REST side of the daemon protocol: one method per operation of the contract, over keep-alive
//! HTTP connections on loopback.

mod endpoint;
mod forward;
mod http;
mod socket;

pub use endpoint::{CLIENT_NAME_HEADER, DaemonEndpoint, TrailCallConfirmation, client_name_header_value};
pub use forward::{ForwardFailure, ForwardedAnswer, ForwardedRequest};
pub use http::{BinaryResponse, ConnectionPool, DaemonWire, LONG_REQUEST_TIMEOUT, REQUEST_TIMEOUT};
pub(crate) use http::{WireRequest, encode_component, unreachable_daemon};
pub use socket::{DaemonSocket, SocketConnectFailure, connect_socket};

include!(concat!(env!("OUT_DIR"), "/operations.rs"));
