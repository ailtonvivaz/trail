//! What a database of an app holds: plain SQLite, Room or Core Data.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataLimits, AppDataSourceKind, AppDataTable, AppDataTablePage};
use trail_logging::LogValue;

use super::plist_values::shortest_double;
use super::{LOG, SqliteCell, SqliteReadOnlyDatabase, truncate_app_data_text};

const INTERNAL_TABLES: [&str; 6] =
    ["android_metadata", "room_master_table", "sqlite_sequence", "Z_METADATA", "Z_MODELCACHE", "Z_PRIMARYKEY"];
const CORE_DATA_INTERNAL_COLUMNS: [&str; 3] = ["Z_PK", "Z_ENT", "Z_OPT"];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorSqliteKind {
    Sqlite,
    Room,
    CoreData,
}

impl IosSimulatorSqliteKind {
    pub fn source_kind(self) -> AppDataSourceKind {
        match self {
            Self::Sqlite => AppDataSourceKind::Sqlite,
            Self::Room => AppDataSourceKind::Room,
            Self::CoreData => AppDataSourceKind::CoreData,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Sqlite => "SQLite",
            Self::Room => "Room",
            Self::CoreData => "CoreData",
        }
    }
}

pub struct IosSimulatorSqliteReader;

impl IosSimulatorSqliteReader {
    pub fn is_sqlite_file(path: &std::path::Path) -> bool {
        use std::io::Read as _;
        let header = std::fs::File::open(path).and_then(|file| {
            let mut header = Vec::with_capacity(16);
            file.take(16).read_to_end(&mut header)?;
            Ok(header)
        });
        match header {
            Ok(header) => header.starts_with(b"SQLite format 3\0"),
            Err(error) => {
                LOG.debug(
                    "Could not inspect a SQLite header",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                );
                false
            }
        }
    }

    pub fn classify(database: &SqliteReadOnlyDatabase) -> TrailResult<IosSimulatorSqliteKind> {
        let names = database.text_column("SELECT name FROM sqlite_master WHERE type = 'table'", 0)?;
        let has = |table: &str| names.iter().any(|name| name == table);
        Ok(if has("Z_METADATA") {
            IosSimulatorSqliteKind::CoreData
        } else if has("room_master_table") {
            IosSimulatorSqliteKind::Room
        } else {
            IosSimulatorSqliteKind::Sqlite
        })
    }

    /// The tables with their row counts, and whether some were left out.
    pub fn table_metadata(
        database: &SqliteReadOnlyDatabase,
        kind: IosSimulatorSqliteKind,
    ) -> TrailResult<(Vec<AppDataTable>, bool)> {
        let names = database.text_column(
            "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name",
            0,
        )?;
        let tables = names
            .iter()
            .take(AppDataLimits::MAXIMUM_TABLES)
            .map(|name| {
                Ok(AppDataTable {
                    name: match kind {
                        IosSimulatorSqliteKind::CoreData => Self::prettify_core_data_table(name),
                        _ => name.clone(),
                    },
                    row_count_is_lower_bound: false,
                    row_count: database.scalar_int64(&format!("SELECT COUNT(*) FROM {}", quote(name)))?,
                    is_internal: INTERNAL_TABLES.contains(&name.as_str()),
                })
            })
            .collect::<TrailResult<Vec<_>>>()?;
        let truncated = names.len() > tables.len();
        Ok((tables, truncated))
    }

    pub fn read_page(
        database: &SqliteReadOnlyDatabase,
        kind: IosSimulatorSqliteKind,
        requested: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailResult<AppDataTablePage> {
        let names = database.text_column("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name", 0)?;
        let actual = names.iter().find(|name| *name == requested).or_else(|| {
            names.iter().find(|name| {
                kind == IosSimulatorSqliteKind::CoreData && Self::prettify_core_data_table(name) == requested
            })
        });
        let Some(actual) = actual else {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The requested App Data table does not exist.",
            )
            .detail("reason", "not_listed")
            .detail("table", requested));
        };

        let quoted = quote(actual);
        let total_rows = database.scalar_int64(&format!("SELECT COUNT(*) FROM {quoted}"))?;
        let mut columns = database.text_column(&format!("PRAGMA table_info({quoted})"), 1)?;
        let is_payload = kind == IosSimulatorSqliteKind::CoreData && !INTERNAL_TABLES.contains(&actual.as_str());
        if is_payload && !include_internal {
            columns.retain(|column| !CORE_DATA_INTERNAL_COLUMNS.contains(&column.as_str()));
        }
        if columns.len() > AppDataLimits::MAXIMUM_COLUMNS {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The App Data table has more columns than the supported bound.",
            )
            .detail("table", requested));
        }

        let raw = if columns.is_empty() {
            let count = limit.min(total_rows - offset.min(total_rows)).max(0);
            vec![Vec::new(); usize::try_from(count).unwrap_or(0)]
        } else {
            let selection = columns.iter().map(|column| quote(column)).collect::<Vec<_>>().join(", ");
            database.rows(&format!("SELECT {selection} FROM {quoted} LIMIT {limit} OFFSET {offset}"))?
        };
        let mut truncated = false;
        let rows = raw
            .iter()
            .map(|row| {
                row.iter()
                    .map(|cell| {
                        let (value, cut) = render(cell);
                        truncated |= cut;
                        value
                    })
                    .collect()
            })
            .collect();
        if is_payload {
            columns = columns.iter().map(|column| Self::prettify_core_data_column(column)).collect();
        }
        Ok(AppDataTablePage {
            columns,
            rows,
            total_rows,
            total_rows_is_lower_bound: false,
            offset,
            truncated,
            note: None,
        })
    }

    /// `ZUSERPROFILE` as `Userprofile`; other names unchanged.
    pub fn prettify_core_data_table(name: &str) -> String {
        if INTERNAL_TABLES.contains(&name) {
            return name.to_owned();
        }
        let Some(bare) = core_data_name(name) else { return name.to_owned() };
        let mut characters = bare.chars();
        match characters.next() {
            Some(first) => format!("{}{}", first.to_ascii_uppercase(), characters.as_str()),
            None => String::new(),
        }
    }

    pub fn prettify_core_data_column(name: &str) -> String {
        if CORE_DATA_INTERNAL_COLUMNS.contains(&name) {
            return name.to_owned();
        }
        core_data_name(name).unwrap_or_else(|| name.to_owned())
    }
}

/// The lowercase name behind a Core Data `Z` identifier.
fn core_data_name(name: &str) -> Option<String> {
    let bare = name.strip_prefix('Z').filter(|_| !name.starts_with("Z_"))?;
    bare.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_').then(|| bare.to_ascii_lowercase())
}

fn quote(identifier: &str) -> String {
    format!("\"{}\"", identifier.replace('"', "\"\""))
}

fn render(cell: &SqliteCell) -> (String, bool) {
    let value = match cell {
        SqliteCell::Null => "NULL".to_owned(),
        SqliteCell::Integer(number) => number.to_string(),
        SqliteCell::Real(number) => shortest_double(*number),
        SqliteCell::Text(text) => return truncate_app_data_text(text),
        SqliteCell::Blob(data) => {
            let preview: String = data.iter().take(32).map(|byte| format!("{byte:02x}")).collect();
            let more = if data.len() > 32 { "…" } else { "" };
            format!("0x{preview}{more} ({} bytes)", data.len())
        }
    };
    truncate_app_data_text(&value)
}
