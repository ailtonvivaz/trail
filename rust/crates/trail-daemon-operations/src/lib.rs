//! What each REST operation of the daemon does: read the request, call the application, map the
//! answer.
//!
//! The transport stays outside: it finds the operation a request names, admits it, keeps its
//! context (confirmation, cancellation) and writes the reply or the error envelope.

#![forbid(unsafe_code)]

mod call;
mod operation;
mod operations;

pub use operation::*;
pub use operations::{
    OperationTable, access_status, microphone_driver_report, microphone_preset_collection, screen_reader_read_response,
};
