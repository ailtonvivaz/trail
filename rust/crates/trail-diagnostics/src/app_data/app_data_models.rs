use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AppDataSourceKind {
    UserDefaults,
    AsyncStorage,
    Sqlite,
    Room,
    CoreData,
    Mmkv,
    File,
}

impl AppDataSourceKind {
    pub const ALL: [Self; 7] =
        [Self::UserDefaults, Self::AsyncStorage, Self::Sqlite, Self::Room, Self::CoreData, Self::Mmkv, Self::File];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::UserDefaults => "userDefaults",
            Self::AsyncStorage => "asyncStorage",
            Self::Sqlite => "sqlite",
            Self::Room => "room",
            Self::CoreData => "coreData",
            Self::Mmkv => "mmkv",
            Self::File => "file",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppDataSource {
    pub kind: AppDataSourceKind,
    pub name: String,
    #[serde(rename = "sourceID")]
    pub source_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppDataEntry {
    pub key: String,
    pub value: String,
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    pub value_type: Option<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppDataGroup {
    pub name: String,
    pub entries: Vec<AppDataEntry>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppDataTable {
    pub name: String,
    pub row_count: i64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub row_count_is_lower_bound: bool,
    pub is_internal: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AppDataContent {
    KeyValue { groups: Vec<AppDataGroup>, note: Option<String>, truncated: bool },
    Tables { tables: Vec<AppDataTable>, note: Option<String>, truncated: bool },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppDataTablePage {
    pub columns: Vec<String>,
    pub rows: Vec<Vec<String>>,
    pub total_rows: i64,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub total_rows_is_lower_bound: bool,
    pub offset: i64,
    pub truncated: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

pub struct AppDataLimits;

impl AppDataLimits {
    pub const DEFAULT_PAGE_LIMIT: i64 = 100;
    pub const MAXIMUM_PAGE_LIMIT: i64 = 500;
    pub const MAXIMUM_CELL_BYTES: usize = 4 * 1_024;
    pub const MAXIMUM_SOURCE_ID_BYTES: usize = 4 * 1_024;
    pub const MAXIMUM_FILE_BYTES: usize = 32 * 1_024 * 1_024;
    pub const MAXIMUM_SOURCES: usize = 512;
    pub const MAXIMUM_GROUPS: usize = 256;
    pub const MAXIMUM_ENTRIES_PER_GROUP: usize = 10_000;
    pub const MAXIMUM_TABLES: usize = 2_048;
    pub const MAXIMUM_COLUMNS: usize = 512;
    pub const MAXIMUM_NAME_BYTES: usize = 1_024;
    pub const MAXIMUM_NOTE_BYTES: usize = 4 * 1_024;
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AppDataListSourcesRequest {
    pub application_id: String,
}

impl AppDataListSourcesRequest {
    pub fn new(application_id: impl Into<String>) -> TrailResult<Self> {
        let application_id = application_id.into();
        AppDataContract::validate_application_id(&application_id)?;
        Ok(Self { application_id })
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AppDataReadContentRequest {
    pub application_id: String,
    pub source_id: String,
}

impl AppDataReadContentRequest {
    pub fn new(application_id: impl Into<String>, source_id: impl Into<String>) -> TrailResult<Self> {
        let (application_id, source_id) = (application_id.into(), source_id.into());
        AppDataContract::validate_application_id(&application_id)?;
        AppDataContract::validate_source_id(&source_id)?;
        Ok(Self { application_id, source_id })
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AppDataReadTableRequest {
    pub application_id: String,
    pub source_id: String,
    pub table: String,
    pub offset: i64,
    pub limit: i64,
    pub include_internal: bool,
}

impl AppDataReadTableRequest {
    pub fn new(
        application_id: impl Into<String>,
        source_id: impl Into<String>,
        table: impl Into<String>,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailResult<Self> {
        let (application_id, source_id, table) = (application_id.into(), source_id.into(), table.into());
        AppDataContract::validate_application_id(&application_id)?;
        AppDataContract::validate_source_id(&source_id)?;
        AppDataContract::validate_table(&table)?;
        if offset < 0 {
            return Err(AppDataContract::invalid("offset", "App Data offset must be non-negative."));
        }
        if !(1..=AppDataLimits::MAXIMUM_PAGE_LIMIT).contains(&limit) {
            return Err(AppDataContract::invalid(
                "limit",
                format!("App Data page limit must be between 1 and {}.", AppDataLimits::MAXIMUM_PAGE_LIMIT),
            ));
        }
        Ok(Self { application_id, source_id, table, offset, limit, include_internal })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash)]
pub struct AppDataSourceListPayload {
    pub sources: Vec<AppDataSource>,
    pub note: Option<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppDataSourceListResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "applicationID")]
    pub application_id: String,
    pub sources: Vec<AppDataSource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub truncated: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AppDataContentResult {
    pub device_id: DeviceId,
    pub session_id: String,
    pub generation: u64,
    pub application_id: String,
    pub source_id: String,
    pub content: AppDataContent,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct AppDataTableResult {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    #[serde(rename = "applicationID")]
    pub application_id: String,
    #[serde(rename = "sourceID")]
    pub source_id: String,
    pub table: String,
    pub page: AppDataTablePage,
}

/// What an App Data request may name.
pub struct AppDataContract;

impl AppDataContract {
    pub fn validate_application_id(value: &str) -> TrailResult<()> {
        let safe = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-');
        if canonical(value, 255) && value.bytes().all(safe) {
            Ok(())
        } else {
            Err(Self::invalid("applicationId", "The App Data application ID is invalid."))
        }
    }

    pub fn validate_source_id(value: &str) -> TrailResult<()> {
        let safe = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b' ');
        if canonical(value, AppDataLimits::MAXIMUM_SOURCE_ID_BYTES)
            && !value.starts_with('/')
            && value
                .split('/')
                .all(|segment| !segment.is_empty() && segment != "." && segment != ".." && segment.bytes().all(safe))
        {
            Ok(())
        } else {
            Err(Self::invalid("sourceId", "The App Data source ID is invalid."))
        }
    }

    pub fn validate_table(value: &str) -> TrailResult<()> {
        if canonical(value, 255) && !value.chars().any(is_control_or_format) {
            Ok(())
        } else {
            Err(Self::invalid("table", "The App Data table name is invalid."))
        }
    }

    fn invalid(field: &str, message: impl Into<String>) -> TrailError {
        TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
    }
}

fn canonical(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty() && value == value.trim() && value.len() <= maximum_bytes
}

/// Unicode general categories Cc and Cf: what cannot be seen in a name.
fn is_control_or_format(character: char) -> bool {
    character.is_control()
        || matches!(
            u32::from(character),
            0x00AD
                | 0x0600..=0x0605
                | 0x061C
                | 0x06DD
                | 0x070F
                | 0x0890..=0x0891
                | 0x08E2
                | 0x180E
                | 0x200B..=0x200F
                | 0x202A..=0x202E
                | 0x2060..=0x2064
                | 0x2066..=0x206F
                | 0xFEFF
                | 0xFFF9..=0xFFFB
                | 0x110BD
                | 0x110CD
                | 0x13430..=0x1343F
                | 0x1BCA0..=0x1BCA3
                | 0x1D173..=0x1D17A
                | 0xE0001
                | 0xE0020..=0xE007F
        )
}
