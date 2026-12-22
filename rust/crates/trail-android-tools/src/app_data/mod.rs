//! Readers of what an app keeps in its own data folder.

mod android_app_data_mmkv_reader;
mod android_app_data_parsers;
mod android_app_data_source_registry;
mod android_app_data_sqlite_reader;

pub use android_app_data_mmkv_reader::*;
pub use android_app_data_parsers::*;
pub use android_app_data_source_registry::*;
pub use android_app_data_sqlite_reader::*;
