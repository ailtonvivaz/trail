//! Read-only queries of a copy of an app's SQLite database.

use std::collections::HashSet;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rusqlite::limits::Limit;
use rusqlite::types::ValueRef;
use rusqlite::{Connection, OpenFlags};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{AppDataContent, AppDataEntry, AppDataGroup, AppDataLimits, AppDataTable, AppDataTablePage};

use super::android_app_data_parsers::AndroidAppDataTextLimit;
use crate::text::utf8_prefix;

const INTERNAL_TABLES: [&str; 3] = ["android_metadata", "room_master_table", "sqlite_sequence"];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidAppDataSqliteKind {
    Sqlite,
    Room,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AndroidAppDataSqliteCell {
    Null,
    Integer(i64),
    Real(f64),
    Text { value: String, truncated: bool },
    Blob { prefix: Vec<u8>, total_bytes: usize },
}

pub struct AndroidAppDataSqliteDatabase {
    connection: Connection,
}

fn database_error(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, "Could not read the Android App Data SQLite snapshot.")
        .detail("cause", cause.to_string())
}

impl AndroidAppDataSqliteDatabase {
    pub fn open(path: &Path) -> TrailResult<Self> {
        Self::open_cancellable(path, Arc::new(AtomicBool::new(false)))
    }

    /// [`Self::open`]; raising `cancelled` interrupts the query in progress, which is how a caller
    /// that stopped waiting stops the work.
    pub fn open_cancellable(path: &Path, cancelled: Arc<AtomicBool>) -> TrailResult<Self> {
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut connection = Connection::open_with_flags(path, flags)
            .map_err(|error| database_error(format!("Could not open the snapshot: {error}")))?;
        connection.busy_timeout(Duration::from_secs(2)).map_err(database_error)?;
        let length = i32::try_from(AppDataLimits::MAXIMUM_FILE_BYTES).unwrap_or(i32::MAX);
        connection.set_limit(Limit::SQLITE_LIMIT_LENGTH, length).map_err(database_error)?;
        connection.progress_handler(1_000, Some(move || cancelled.load(Ordering::Relaxed))).map_err(database_error)?;
        connection
            .execute_batch("PRAGMA query_only=ON")
            .map_err(|error| database_error(format!("Could not enforce query-only mode: {error}")))?;
        Ok(Self { connection })
    }

    pub fn scalar_int64(&self, sql: &str) -> TrailResult<i64> {
        match self.rows(sql)?.first().and_then(|row| row.first()) {
            Some(AndroidAppDataSqliteCell::Integer(value)) => Ok(*value),
            _ => Err(database_error("Expected one integer result.")),
        }
    }

    pub fn text_column(&self, sql: &str, index: usize) -> TrailResult<Vec<String>> {
        self.rows(sql)?
            .into_iter()
            .map(|mut row| match (index < row.len()).then(|| row.swap_remove(index)) {
                Some(AndroidAppDataSqliteCell::Text { value, .. }) => Ok(value),
                _ => Err(database_error("Expected one text column.")),
            })
            .collect()
    }

    pub fn rows(&self, sql: &str) -> TrailResult<Vec<Vec<AndroidAppDataSqliteCell>>> {
        let mut statement = self.connection.prepare(sql).map_err(database_error)?;
        let count = statement.column_count();
        let mut rows = statement.query([]).map_err(database_error)?;
        let mut result = Vec::new();
        while let Some(row) = rows.next().map_err(database_error)? {
            let mut cells = Vec::with_capacity(count);
            for index in 0..count {
                cells.push(match row.get_ref(index).map_err(database_error)? {
                    ValueRef::Null => AndroidAppDataSqliteCell::Null,
                    ValueRef::Integer(value) => AndroidAppDataSqliteCell::Integer(value),
                    ValueRef::Real(value) => AndroidAppDataSqliteCell::Real(value),
                    ValueRef::Text(bytes) => {
                        let (value, truncated) = bounded_text(bytes);
                        AndroidAppDataSqliteCell::Text { value, truncated }
                    }
                    ValueRef::Blob(bytes) => AndroidAppDataSqliteCell::Blob {
                        prefix: bytes[..bytes.len().min(32)].to_vec(),
                        total_bytes: bytes.len(),
                    },
                });
            }
            result.push(cells);
        }
        Ok(result)
    }
}

fn bounded_text(bytes: &[u8]) -> (String, bool) {
    if bytes.len() <= AppDataLimits::MAXIMUM_CELL_BYTES {
        return (String::from_utf8_lossy(bytes).into_owned(), false);
    }
    let prefix = utf8_prefix(bytes, AppDataLimits::MAXIMUM_CELL_BYTES - "…".len()).unwrap_or("");
    (format!("{prefix}…"), true)
}

pub struct AndroidAppDataSqliteReader;

impl AndroidAppDataSqliteReader {
    pub fn has_sqlite_header(data: &[u8]) -> bool {
        data.starts_with(b"SQLite format 3\0")
    }

    fn table_names(database: &AndroidAppDataSqliteDatabase, clause: &str) -> TrailResult<Vec<String>> {
        let limit = AppDataLimits::MAXIMUM_TABLES + 1;
        database.text_column(&format!("SELECT name FROM sqlite_master WHERE type = 'table' {clause}LIMIT {limit}"), 0)
    }

    pub fn classify(database: &AndroidAppDataSqliteDatabase) -> TrailResult<AndroidAppDataSqliteKind> {
        let names: HashSet<String> = Self::table_names(database, "")?.into_iter().collect();
        Ok(if names.contains("room_master_table") {
            AndroidAppDataSqliteKind::Room
        } else {
            AndroidAppDataSqliteKind::Sqlite
        })
    }

    /// The tables a read can name, with their row counts, and whether some were left out.
    pub fn table_metadata(database: &AndroidAppDataSqliteDatabase) -> TrailResult<(Vec<AppDataTable>, bool)> {
        let names = Self::table_names(database, "AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name ")?;
        // Metadata only advertises names a table read can repeat verbatim.
        let valid: Vec<&String> = names.iter().filter(|name| Self::is_requestable(name)).collect();
        let tables = valid
            .iter()
            .take(AppDataLimits::MAXIMUM_TABLES)
            .map(|name| {
                Ok(AppDataTable {
                    name: (*name).clone(),
                    row_count_is_lower_bound: false,
                    row_count: database.scalar_int64(&format!("SELECT COUNT(*) FROM {}", quote(name)))?,
                    is_internal: Self::is_internal(name),
                })
            })
            .collect::<TrailResult<Vec<_>>>()?;
        let truncated = names.len() != valid.len() || valid.len() > tables.len();
        Ok((tables, truncated))
    }

    pub fn read_async_storage(database: &AndroidAppDataSqliteDatabase) -> TrailResult<AppDataContent> {
        if !Self::table_names(database, "")?.iter().any(|name| name == "catalystLocalStorage") {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The Android AsyncStorage database does not contain catalystLocalStorage.",
            )
            .detail("table", "catalystLocalStorage"));
        }
        let limit = AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP + 1;
        let rows = database.rows(&format!("SELECT key, value FROM catalystLocalStorage ORDER BY key LIMIT {limit}"))?;
        let mut entries = Vec::new();
        let mut truncated = rows.len() > AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP;
        for row in rows.iter().take(AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP) {
            let [key, value] = &row[..] else { continue };
            let (key, key_cut) = render(key);
            if key.len() > AppDataLimits::MAXIMUM_NAME_BYTES {
                truncated = true;
                continue;
            }
            let (value, value_cut) = render(value);
            truncated |= key_cut || value_cut;
            entries.push(AppDataEntry { key, value, value_type: Some("string".to_owned()), truncated: value_cut });
        }
        Ok(AppDataContent::KeyValue {
            groups: vec![AppDataGroup { name: "RKStorage".to_owned(), entries, truncated }],
            note: None,
            truncated,
        })
    }

    pub fn read_page(
        database: &AndroidAppDataSqliteDatabase,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailResult<AppDataTablePage> {
        if offset < 0 || !(1..=AppDataLimits::MAXIMUM_PAGE_LIMIT).contains(&limit) || !Self::is_requestable(table) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The Android App Data table page request is outside the supported bounds.",
            ));
        }
        let names = Self::table_names(database, "ORDER BY name ")?;
        let failure = |code, message: &str| TrailError::new(code, message).detail("table", table);
        if !names.iter().any(|name| name == table) {
            return Err(failure(
                TrailErrorCode::TargetNotFound,
                "The requested Android App Data table does not exist.",
            )
            .detail("reason", "not_listed"));
        }
        if !include_internal && Self::is_internal(table) {
            return Err(failure(
                TrailErrorCode::Forbidden,
                "Reading an Android App Data internal table requires explicit opt-in.",
            ));
        }
        let quoted = quote(table);
        let total_rows = database.scalar_int64(&format!("SELECT COUNT(*) FROM {quoted}"))?;
        let columns = database.text_column(&format!("PRAGMA table_info({quoted})"), 1)?;
        if columns.len() > AppDataLimits::MAXIMUM_COLUMNS
            || columns.iter().any(|column| column.len() > AppDataLimits::MAXIMUM_NAME_BYTES)
        {
            return Err(failure(
                TrailErrorCode::CapabilityUnavailable,
                "The Android App Data table exceeds the supported column bound.",
            ));
        }
        let raw = if columns.is_empty() {
            Vec::new()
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

    fn is_internal(name: &str) -> bool {
        INTERNAL_TABLES.contains(&name) || name.starts_with("sqlite_")
    }

    fn is_requestable(name: &str) -> bool {
        !name.is_empty() && name == name.trim() && name.len() <= 255 && !name.chars().any(char::is_control)
    }
}

fn quote(identifier: &str) -> String {
    format!("\"{}\"", identifier.replace('"', "\"\""))
}

fn render(cell: &AndroidAppDataSqliteCell) -> (String, bool) {
    match cell {
        AndroidAppDataSqliteCell::Null => ("NULL".to_owned(), false),
        AndroidAppDataSqliteCell::Integer(number) => (number.to_string(), false),
        // `{:?}` keeps the `.0` of a whole number.
        AndroidAppDataSqliteCell::Real(number) => (format!("{number:?}"), false),
        AndroidAppDataSqliteCell::Text { value, truncated } => {
            let (value, cut) = AndroidAppDataTextLimit::truncate(value);
            (value, *truncated || cut)
        }
        AndroidAppDataSqliteCell::Blob { prefix, total_bytes } => {
            let hex: String = prefix.iter().map(|byte| format!("{byte:02x}")).collect();
            let more = if *total_bytes > prefix.len() { "…" } else { "" };
            AndroidAppDataTextLimit::truncate(&format!("0x{hex}{more} ({total_bytes} bytes)"))
        }
    }
}
