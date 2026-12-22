use std::path::PathBuf;

use rusqlite::Connection;
use tempfile::TempDir;
use trail_base::TrailErrorCode;
use trail_diagnostics::{AppDataContent, AppDataLimits, AppDataTablePage};

use crate::*;

fn fixture(statements: &[&str]) -> (TempDir, PathBuf) {
    let directory = tempfile::tempdir().unwrap();
    let path = directory.path().join("fixture.db");
    let writable = Connection::open(&path).unwrap();
    for statement in statements {
        writable.execute_batch(statement).unwrap();
    }
    drop(writable);
    (directory, path)
}

fn page(
    database: &AndroidAppDataSqliteDatabase,
    table: &str,
    offset: i64,
    limit: i64,
    include_internal: bool,
) -> trail_base::TrailResult<AppDataTablePage> {
    AndroidAppDataSqliteReader::read_page(database, table, offset, limit, include_internal)
}

#[test]
fn room_metadata_and_bounded_pages_come_from_a_query_only_database() {
    let (_directory, path) = fixture(&[
        "CREATE TABLE room_master_table(id INTEGER, identity_hash TEXT);",
        "CREATE TABLE items(id INTEGER, value TEXT, payload BLOB);",
        "INSERT INTO items VALUES(1, 'one', X'DEAD');",
        "INSERT INTO items VALUES(2, 'two', NULL);",
        "INSERT INTO items VALUES(3, 'three', X'0102');",
    ]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    assert_eq!(AndroidAppDataSqliteReader::classify(&database).unwrap(), AndroidAppDataSqliteKind::Room);
    let (tables, _) = AndroidAppDataSqliteReader::table_metadata(&database).unwrap();
    assert!(tables.iter().find(|table| table.name == "room_master_table").unwrap().is_internal);
    assert_eq!(tables.iter().find(|table| table.name == "items").unwrap().row_count, 3);

    let items = page(&database, "items", 1, 1, false).unwrap();
    assert_eq!(items.columns, ["id", "value", "payload"]);
    assert_eq!(items.rows, [["2", "two", "NULL"]]);
    assert_eq!((items.total_rows, items.offset), (3, 1));
    assert!(page(&database, "room_master_table", 0, 1, false).is_err());
    let internal = page(&database, "room_master_table", 0, 1, true).unwrap();
    assert_eq!(internal.columns, ["id", "identity_hash"]);
}

#[test]
fn a_table_name_is_checked_against_the_database_before_any_sql() {
    let (_directory, path) = fixture(&["CREATE TABLE safe(value TEXT);"]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    let error = page(&database, "safe\"; DROP TABLE safe;--", 0, 100, true).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    let (tables, _) = AndroidAppDataSqliteReader::table_metadata(&database).unwrap();
    assert!(tables.iter().any(|table| table.name == "safe"));
}

#[test]
fn blobs_are_rendered_and_oversized_cells_truncated() {
    let large = "x".repeat(AppDataLimits::MAXIMUM_CELL_BYTES + 100);
    let insert = format!("INSERT INTO cells VALUES('{large}', X'DEAD');");
    let (_directory, path) = fixture(&["CREATE TABLE cells(value TEXT, payload BLOB);", &insert]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    let cells = page(&database, "cells", 0, 10, false).unwrap();
    assert!(cells.truncated);
    assert!(cells.rows[0][0].ends_with('…'));
    assert!(cells.rows[0][0].len() <= AppDataLimits::MAXIMUM_CELL_BYTES);
    assert_eq!(cells.rows[0][1], "0xdead (2 bytes)");
}

#[test]
fn rk_storage_is_read_as_key_value_data() {
    let (_directory, path) = fixture(&[
        "CREATE TABLE catalystLocalStorage(key TEXT PRIMARY KEY, value TEXT);",
        "INSERT INTO catalystLocalStorage VALUES('user', '{\"id\":1}');",
        "INSERT INTO catalystLocalStorage VALUES('flag', 'true');",
    ]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    let content = AndroidAppDataSqliteReader::read_async_storage(&database).unwrap();
    let AppDataContent::KeyValue { groups, truncated, .. } = content else {
        panic!("expected key-value App Data");
    };
    assert!(!truncated);
    let entries: Vec<String> =
        groups[0].entries.iter().map(|entry| format!("{}={}", entry.key, entry.value)).collect();
    assert_eq!(entries, ["flag=true", "user={\"id\":1}"]);
}

#[test]
fn the_snapshot_refuses_writes() {
    let (_directory, path) = fixture(&["CREATE TABLE values_table(value INTEGER);"]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    assert!(database.rows("INSERT INTO values_table VALUES(1)").is_err());
}

#[test]
fn metadata_omits_table_names_a_request_cannot_repeat() {
    let create = format!("CREATE TABLE \"{}\"(value TEXT);", "x".repeat(256));
    let (_directory, path) = fixture(&[&create]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    let (tables, truncated) = AndroidAppDataSqliteReader::table_metadata(&database).unwrap();
    assert!(tables.is_empty());
    assert!(truncated);
}

#[test]
fn sqlite_bookkeeping_tables_require_opting_in() {
    let (_directory, path) = fixture(&[
        "CREATE TABLE items(id INTEGER PRIMARY KEY, value TEXT);",
        "CREATE INDEX items_value ON items(value);",
        "ANALYZE;",
    ]);
    let database = AndroidAppDataSqliteDatabase::open(&path).unwrap();
    assert!(page(&database, "sqlite_stat1", 0, 1, false).is_err());
    assert_eq!(page(&database, "sqlite_stat1", 0, 1, true).unwrap().columns, ["tbl", "idx", "stat"]);
}
