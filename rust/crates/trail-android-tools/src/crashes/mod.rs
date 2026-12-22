//! What Android writes about a crash: log lines, debuggerd reports and dropbox entries.

mod android_crash_log_reader;
mod android_crash_text;
mod android_crash_watcher;
mod android_dropbox_parser;

pub use android_crash_log_reader::*;
pub use android_crash_text::AndroidCrashText;
pub(crate) use android_crash_text::leading_number;
pub use android_dropbox_parser::*;
