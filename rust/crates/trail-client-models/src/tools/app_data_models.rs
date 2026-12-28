//! An app's stored data: its sources, their contents and table pages.

use serde::{Deserialize, Serialize};

use crate::{ResponseMetadata, TrailClientError, TrailClientErrorCode, TrailErrorDetail};
use crate::{invalid_output, wire_metadata};

crate::wire_enum! {
    AppDataSourceKind {
        UserDefaults => "userDefaults",
        AsyncStorage => "asyncStorage",
        Sqlite => "sqlite",
        Room => "room",
        CoreData => "coreData",
        Mmkv => "mmkv",
        File => "file",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataSource {
    pub kind: AppDataSourceKind,
    pub name: String,
    #[serde(rename = "sourceId")]
    pub source_id: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataEntry {
    pub key: String,
    pub value: String,
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    pub r#type: Option<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataGroup {
    pub name: String,
    pub entries: Vec<AppDataEntry>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataTable {
    pub name: String,
    #[serde(rename = "rowCount")]
    pub row_count: i64,
    #[serde(rename = "rowCountIsLowerBound", skip_serializing_if = "Option::is_none")]
    pub row_count_is_lower_bound: Option<bool>,
    #[serde(rename = "internal")]
    pub is_internal: bool,
}

crate::wire_enum! {
    AppDataContentKind {
        KeyValue => "keyValue",
        Tables => "tables",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataSourceList {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    pub sources: Vec<AppDataSource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub truncated: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataContentResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "sourceId")]
    pub source_id: String,
    pub kind: AppDataContentKind,
    pub groups: Vec<AppDataGroup>,
    pub tables: Vec<AppDataTable>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub truncated: bool,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AppDataTableResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "applicationId")]
    pub application_id: String,
    #[serde(rename = "sourceId")]
    pub source_id: String,
    pub table: String,
    pub columns: Vec<String>,
    pub rows: Vec<Vec<String>>,
    #[serde(rename = "totalRows")]
    pub total_rows: i64,
    #[serde(rename = "totalRowsIsLowerBound", skip_serializing_if = "Option::is_none")]
    pub total_rows_is_lower_bound: Option<bool>,
    pub offset: i64,
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub metadata: ResponseMetadata,
}

pub struct AppDataClientLimits;

impl AppDataClientLimits {
    pub const DEFAULT_PAGE_LIMIT: i64 = 100;
    pub const MAXIMUM_PAGE_LIMIT: i64 = 500;
}

/// What an App Data request must satisfy before it is sent.
pub struct AppDataClientContract;

impl AppDataClientContract {
    pub fn validate_application_id(value: &str) -> Result<(), TrailClientError> {
        let allowed = |c: char| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-');
        if canonical(value, 255) && value.chars().all(allowed) { Ok(()) } else { Err(invalid("applicationId")) }
    }

    pub fn validate_source_id(value: &str) -> Result<(), TrailClientError> {
        if canonical(value, 4_096) && !Self::is_unsafe_source_id(value) { Ok(()) } else { Err(invalid("sourceId")) }
    }

    /// Too long, absolute, or a path that leaves the app's data.
    fn is_unsafe_source_id(value: &str) -> bool {
        value.is_empty()
            || value.len() > 4_096
            || value.starts_with('/')
            || value.split('/').any(|segment| segment.is_empty() || segment == "." || segment == "..")
    }

    pub fn validate_table(value: &str, offset: i64, limit: i64) -> Result<(), TrailClientError> {
        if !canonical(value, 255) {
            return Err(invalid("table"));
        }
        if offset < 0 {
            return Err(invalid("offset"));
        }
        if !(1..=AppDataClientLimits::MAXIMUM_PAGE_LIMIT).contains(&limit) {
            return Err(invalid("limit"));
        }
        Ok(())
    }
}

fn canonical(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty() && value == crate::basics::trimmed(value) && value.len() <= maximum_bytes
}

fn invalid(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, "The App Data request is invalid.")
        .with_details(vec![TrailErrorDetail::new("field", field)])
}

// Reading the wire.

const MAXIMUM_NOTE_BYTES: usize = 4096;

fn bounded_note(note: &Option<String>) -> bool {
    note.as_ref().is_none_or(|note| note.len() <= MAXIMUM_NOTE_BYTES)
}

fn generation(source: i64) -> Result<u64, TrailClientError> {
    u64::try_from(source).ok().filter(|&generation| generation > 0).ok_or_else(|| invalid_output("appData.generation"))
}

impl TryFrom<trail_api::AppDataSource> for AppDataSource {
    type Error = TrailClientError;

    fn try_from(source: trail_api::AppDataSource) -> Result<Self, TrailClientError> {
        use trail_api::AppDataSourceKind as Wire;
        let kind = match source.kind {
            Wire::UserDefaults => AppDataSourceKind::UserDefaults,
            Wire::AsyncStorage => AppDataSourceKind::AsyncStorage,
            Wire::Sqlite => AppDataSourceKind::Sqlite,
            Wire::Room => AppDataSourceKind::Room,
            Wire::CoreData => AppDataSourceKind::CoreData,
            Wire::Mmkv => AppDataSourceKind::Mmkv,
            Wire::File => AppDataSourceKind::File,
        };
        if source.name.is_empty()
            || source.name.len() > 1024
            || AppDataClientContract::is_unsafe_source_id(&source.source_id)
        {
            return Err(invalid_output("appData.source"));
        }
        Ok(Self { kind, name: source.name, source_id: source.source_id })
    }
}

impl TryFrom<trail_api::AppDataSourcesResponse> for AppDataSourceList {
    type Error = TrailClientError;

    fn try_from(source: trail_api::AppDataSourcesResponse) -> Result<Self, TrailClientError> {
        if source.sources.len() > 512 || !bounded_note(&source.note) {
            return Err(invalid_output("appData.sources"));
        }
        let generation = generation(source.generation)?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            application_id: source.application_id,
            sources: source.sources.into_iter().map(AppDataSource::try_from).collect::<Result<_, _>>()?,
            note: source.note,
            truncated: source.truncated,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::AppDataContentResponse> for AppDataContentResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::AppDataContentResponse) -> Result<Self, TrailClientError> {
        let (kind, other_is_empty) = match source.kind {
            trail_api::AppDataContentKind::KeyValue => (AppDataContentKind::KeyValue, source.tables.is_empty()),
            trail_api::AppDataContentKind::Tables => (AppDataContentKind::Tables, source.groups.is_empty()),
        };
        let groups_bounded = source.groups.iter().all(|group| {
            group.name.len() <= 1024
                && group.entries.len() <= 10_000
                && group.entries.iter().all(|entry| entry.key.len() <= 1024 && entry.value.len() <= 4096)
        });
        let tables_bounded = source.tables.iter().all(|table| table.name.len() <= 1024 && table.row_count >= 0);
        if !(other_is_empty
            && source.groups.len() <= 256
            && source.tables.len() <= 2048
            && groups_bounded
            && tables_bounded
            && bounded_note(&source.note))
        {
            return Err(invalid_output("appData.content"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            application_id: source.application_id,
            source_id: source.source_id,
            kind,
            groups: source
                .groups
                .into_iter()
                .map(|group| AppDataGroup {
                    name: group.name,
                    entries: group
                        .entries
                        .into_iter()
                        .map(|entry| AppDataEntry {
                            key: entry.key,
                            value: entry.value,
                            r#type: entry.r#type,
                            truncated: entry.truncated,
                        })
                        .collect(),
                    truncated: group.truncated,
                })
                .collect(),
            tables: source
                .tables
                .into_iter()
                .map(|table| AppDataTable {
                    name: table.name,
                    row_count: table.row_count,
                    row_count_is_lower_bound: table.row_count_is_lower_bound,
                    is_internal: table.internal,
                })
                .collect(),
            note: source.note,
            truncated: source.truncated,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::AppDataTableResponse> for AppDataTableResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::AppDataTableResponse) -> Result<Self, TrailClientError> {
        let columns = source.columns.len();
        if !(source.offset >= 0
            && source.total_rows >= 0
            && columns <= 512
            && source.rows.len() as i64 <= AppDataClientLimits::MAXIMUM_PAGE_LIMIT
            && source.rows.iter().all(|row| row.len() == columns && row.iter().all(|cell| cell.len() <= 4096))
            && source.columns.iter().all(|column| column.len() <= 1024)
            && bounded_note(&source.note))
        {
            return Err(invalid_output("appData.table"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            application_id: source.application_id,
            source_id: source.source_id,
            table: source.table,
            columns: source.columns,
            rows: source.rows,
            total_rows: source.total_rows,
            total_rows_is_lower_bound: source.total_rows_is_lower_bound,
            offset: source.offset,
            truncated: source.truncated,
            note: source.note,
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn metadata() -> trail_api::ResponseMetadata {
        trail_api::ResponseMetadata {
            protocol_version: trail_api::ProtocolVersion { major: 0, minor: 1 },
            correlation_id: "corr".to_owned(),
        }
    }

    fn sources(kind: trail_api::AppDataSourceKind, id: &str) -> trail_api::AppDataSourcesResponse {
        trail_api::AppDataSourcesResponse {
            device_id: "ios-simulator:fixture".to_owned(),
            session_id: "session-app-data".to_owned(),
            generation: 2,
            application_id: "com.example.app".to_owned(),
            sources: vec![trail_api::AppDataSource { kind, name: "UserDefaults".to_owned(), source_id: id.to_owned() }],
            note: None,
            truncated: false,
            metadata: metadata(),
        }
    }

    #[test]
    fn source_mapping_preserves_bounded_identity() {
        let result = AppDataSourceList::try_from(sources(
            trail_api::AppDataSourceKind::UserDefaults,
            "Library/Preferences/com.example.app.plist",
        ))
        .unwrap();
        assert_eq!(result.sources[0].kind, AppDataSourceKind::UserDefaults);
        assert_eq!(result.generation, 2);
    }

    #[test]
    fn unsafe_daemon_source_paths_are_refused() {
        let unsafe_source = sources(trail_api::AppDataSourceKind::Sqlite, "../outside.sqlite");
        assert!(AppDataSourceList::try_from(unsafe_source).is_err());
    }

    #[test]
    fn table_mapping_preserves_pagination() {
        let result = AppDataTableResult::try_from(trail_api::AppDataTableResponse {
            device_id: "ios-simulator:fixture".to_owned(),
            session_id: "session-app-data".to_owned(),
            generation: 2,
            application_id: "com.example.app".to_owned(),
            source_id: "Documents/items.sqlite".to_owned(),
            table: "items".to_owned(),
            columns: vec!["id".to_owned(), "value".to_owned()],
            rows: vec![vec!["2".to_owned(), "two".to_owned()]],
            total_rows: 3,
            total_rows_is_lower_bound: Some(true),
            offset: 1,
            truncated: false,
            note: None,
            metadata: metadata(),
        })
        .unwrap();
        assert_eq!(result.offset, 1);
        assert_eq!(result.total_rows, 3);
        assert_eq!(result.total_rows_is_lower_bound, Some(true));
        assert_eq!(result.rows, [["2", "two"]]);
    }
}
