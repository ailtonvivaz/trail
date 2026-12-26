//! The rules the iOS Simulator and the physical iPhone share: turning the accessibility tree into
//! targets, reading crash reports and logs, and journaling what VoiceOver says.

pub mod accessibility;
mod crash_report_parser;
mod log_backfill_parser;
mod signal_broadcast;
mod text;
pub mod voice_over;

pub use accessibility::*;
pub use crash_report_parser::*;
pub use log_backfill_parser::*;
pub use signal_broadcast::*;
pub use voice_over::*;
