//! What VoiceOver says, read from the log of its process.

mod log_journal;
mod log_journal_models;
mod log_line;
mod receipt_wait;
mod screen_reader_mapping;

pub use log_journal::*;
pub use log_journal_models::*;
pub use log_line::*;
pub use receipt_wait::*;
