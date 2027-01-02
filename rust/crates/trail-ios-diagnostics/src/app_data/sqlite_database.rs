//! Read-only queries of a copy of an app's SQLite database.

use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use rusqlite::types::ValueRef;
use rusqlite::{Connection, OpenFlags};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, PartialEq)]
pub enum SqliteCell {
    Null,
    Integer(i64),
    Real(f64),
    Text(String),
    Blob(Vec<u8>),
}

pub struct SqliteReadOnlyDatabase {
    connection: Connection,
}

fn database_error(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read the App Data database.")
        .retryable(true)
        .detail("cause", cause.to_string())
}

impl SqliteReadOnlyDatabase {
    /// Opens `path` read-only; raising `cancelled` interrupts the query in progress.
    pub fn open(path: &Path, cancelled: Arc<AtomicBool>) -> TrailResult<Self> {
        let open_error = |error: rusqlite::Error| {
            TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not open the App Data database read-only.")
                .retryable(true)
                .detail("cause", error.to_string())
        };
        let flags = OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX;
        let mut connection = Connection::open_with_flags(path, flags).map_err(open_error)?;
        connection.busy_timeout(Duration::from_secs(2)).map_err(open_error)?;
        connection.progress_handler(1_000, Some(move || cancelled.load(Ordering::Relaxed))).map_err(open_error)?;
        Ok(Self { connection })
    }

    pub fn scalar_int64(&self, sql: &str) -> TrailResult<i64> {
        match self.rows(sql)?.first().and_then(|row| row.first()) {
            Some(SqliteCell::Integer(value)) => Ok(*value),
            _ => Err(database_error("Expected one integer result.")),
        }
    }

    pub fn text_column(&self, sql: &str, index: usize) -> TrailResult<Vec<String>> {
        self.rows(sql)?
            .into_iter()
            .map(|mut row| match (index < row.len()).then(|| row.swap_remove(index)) {
                Some(SqliteCell::Text(value)) => Ok(value),
                _ => Err(database_error("Expected a text column.")),
            })
            .collect()
    }

    pub fn rows(&self, sql: &str) -> TrailResult<Vec<Vec<SqliteCell>>> {
        let mut statement = self.connection.prepare(sql).map_err(database_error)?;
        let count = statement.column_count();
        let mut rows = statement.query([]).map_err(database_error)?;
        let mut result = Vec::new();
        while let Some(row) = rows.next().map_err(database_error)? {
            let mut cells = Vec::with_capacity(count);
            for index in 0..count {
                cells.push(match row.get_ref(index).map_err(database_error)? {
                    ValueRef::Null => SqliteCell::Null,
                    ValueRef::Integer(value) => SqliteCell::Integer(value),
                    ValueRef::Real(value) => SqliteCell::Real(value),
                    ValueRef::Text(bytes) => SqliteCell::Text(String::from_utf8_lossy(bytes).into_owned()),
                    ValueRef::Blob(bytes) => SqliteCell::Blob(bytes.to_vec()),
                });
            }
            result.push(cells);
        }
        Ok(result)
    }
}
