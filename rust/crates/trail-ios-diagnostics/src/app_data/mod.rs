//! Readers of what an app keeps in its data container, which is a folder of the host.

mod app_data_reader;
mod container_scan;
mod mmkv_reader;
mod plist_values;
mod sqlite_database;
mod sqlite_reader;
mod text_limit;
mod tool_provider;

pub use app_data_reader::IosSimulatorAppDataReader;
pub use mmkv_reader::{IosSimulatorMmkvReader, MmkvError};
pub use sqlite_database::{SqliteCell, SqliteReadOnlyDatabase};
pub use sqlite_reader::{IosSimulatorSqliteKind, IosSimulatorSqliteReader};
pub use text_limit::truncate_app_data_text;

pub(crate) static LOG: trail_logging::Logger = trail_logging::Logger::new(trail_logging::Area::Ios, "app-data");
