//! Reading logcat: the guest's clock and the parser of its formats.

mod android_log_backfill_parser;
mod android_logcat_time;
mod android_logs_tool_provider;

pub use android_log_backfill_parser::*;
pub use android_logcat_time::AndroidLogcatTime;
#[cfg(test)]
pub(crate) use android_logs_tool_provider::AndroidLogProviderEmitter;
