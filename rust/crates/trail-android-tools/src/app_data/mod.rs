//! Readers of what an app keeps in its own data folder.

mod android_app_data_change_watcher;
mod android_app_data_command_client;
mod android_app_data_mmkv_reader;
mod android_app_data_parsers;
mod android_app_data_reader;
mod android_app_data_shell;
mod android_app_data_source_registry;
mod android_app_data_sqlite_reader;
mod android_app_data_tool_provider;

pub use android_app_data_change_watcher::{
    ANDROID_MMKV_READ_INTERVAL, AndroidAppDataChangeHub, AndroidAppDataInotify, AndroidAppDataInotifyEvent,
    AndroidAppDataWatchKey,
};
pub use android_app_data_command_client::AndroidAppDataCommandClient;
pub use android_app_data_mmkv_reader::*;
pub use android_app_data_parsers::*;
pub use android_app_data_reader::{AndroidAppDataReader, AndroidAppDataStorage};
pub use android_app_data_source_registry::*;
pub use android_app_data_sqlite_reader::*;
