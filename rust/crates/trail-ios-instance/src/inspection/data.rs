//! Storage is an owner-only management read. The driver never learns a path on
//! the host. Resolve the opaque source against this generation on every request.
use super::Inner;
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    AppDataContent, AppDataContract, AppDataEntry, AppDataGroup, AppDataLimits as Limits, AppDataReadTableRequest,
    AppDataSource, AppDataSourceKind as Kind, AppDataSourceListPayload, AppDataTable, AppDataTablePage,
};
use trail_instance::{disconnected, invalid_reply};

#[derive(Deserialize)]
struct Inventory {
    sources: Vec<Source>,
    partial: bool,
}

#[derive(Deserialize)]
struct Source {
    source: String,
    kind: String,
}

#[derive(Deserialize)]
struct Content {
    source: String,
    kind: String,
    text: Option<String>,
    tables: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct Page {
    source: String,
    table: String,
    columns: Vec<String>,
    rows: Vec<Vec<Value>>,
    offset: i64,
    more: bool,
}

fn missing() -> TrailError {
    TrailError::new(TrailErrorCode::TargetNotFound, "This app data source or table is no longer available.")
}

async fn read<T: DeserializeOwned>(inner: &Inner, operation: &str, args: Value) -> TrailResult<T> {
    if inner.ended.is_cancelled() {
        return Err(disconnected());
    }
    let reply = inner.lease.read_app_data(operation, args).await?;
    serde_json::from_value(reply).map_err(|_| invalid_reply("app_data_response"))
}

impl Source {
    fn describe(&self, generation: &str) -> TrailResult<AppDataSource> {
        let name = &self.source;
        let preference = name.starts_with("Library/Preferences/") && name.ends_with(".plist");
        if !(preference || name.starts_with("Documents/") || name.starts_with("Library/Application Support/"))
            || name.len() > Limits::MAXIMUM_NAME_BYTES
            || name.contains('\\')
            || name.chars().any(char::is_control)
            || name.split('/').any(|part| part.is_empty() || part.starts_with('.'))
        {
            return Err(invalid_reply("app_data_source"));
        }
        let kind = match self.kind.as_str() {
            "plist" if preference => Kind::UserDefaults,
            "text" | "json" | "plist" if !preference => Kind::File,
            "sqlite" if !preference => Kind::Sqlite,
            _ => return Err(invalid_reply("app_data_kind")),
        };
        let mut digest = Sha256::new();
        for value in [generation, &self.kind, name] {
            digest.update(value.as_bytes());
            digest.update([0_u8]);
        }
        Ok(AppDataSource { kind, name: name.clone(), source_id: format!("app-{:x}", digest.finalize()) })
    }
}

async fn list(inner: &Inner) -> TrailResult<Vec<(AppDataSource, Source)>> {
    let (items, _) = inventory(inner).await?;
    Ok(items)
}

async fn inventory(inner: &Inner) -> TrailResult<(Vec<(AppDataSource, Source)>, bool)> {
    let result: Inventory = read(inner, "data_sources", json!({})).await?;
    if result.sources.len() > 128 {
        return Err(invalid_reply("app_data_count"));
    }
    let mut ids = HashSet::new();
    let mut items = Vec::new();
    for item in result.sources {
        let description = item.describe(&inner.lease.target.generation)?;
        if !ids.insert(description.source_id.clone()) {
            return Err(invalid_reply("app_data_duplicate"));
        }
        items.push((description, item));
    }
    Ok((items, result.partial))
}

pub(super) async fn sources(inner: &Inner) -> TrailResult<AppDataSourceListPayload> {
    let (items, truncated) = inventory(inner).await?;
    Ok(AppDataSourceListPayload {
        sources: items.into_iter().map(|(source, _)| source).collect(),
        truncated,
        note: None,
    })
}

async fn open(inner: &Inner, id: &str) -> TrailResult<Content> {
    let source = list(inner)
        .await?
        .into_iter()
        .find(|(item, _)| item.source_id == id)
        .map(|(_, source)| source)
        .ok_or_else(missing)?;
    let item: Content = read(inner, "data_content", json!({"source":source.source})).await?;
    if item.source != source.source || item.kind != source.kind {
        return Err(invalid_reply("app_data_mismatch"));
    }
    Ok(item)
}

fn text_value(value: Value) -> String {
    if let Value::String(text) = value { text } else { value.to_string() }
}

fn entry(key: String, value: Value) -> AppDataEntry {
    let value_type = match &value {
        Value::Null => "null",
        Value::Bool(_) => "boolean",
        Value::Number(_) => "number",
        Value::String(_) => "string",
        Value::Array(_) => "array",
        Value::Object(_) => "object",
    };
    let mut text = text_value(value);
    let truncated = text.len() > Limits::MAXIMUM_CELL_BYTES;
    if truncated {
        text.truncate(text.floor_char_boundary(Limits::MAXIMUM_CELL_BYTES));
    }
    AppDataEntry { key, value: text, value_type: Some(value_type.into()), truncated }
}

fn file(item: Content, text: String) -> TrailResult<AppDataContent> {
    if text.len() > 1024 * 1024 || text.contains('\0') {
        return Err(invalid_reply("app_data_text"));
    }
    let value: Value = if item.kind == "text" {
        Value::String(text)
    } else {
        serde_json::from_str(&text).map_err(|_| invalid_reply("app_data_json"))?
    };
    let mut truncated = false;
    let mut entries = Vec::new();
    let mut append = |key: String, value: Value| {
        if entries.len() >= Limits::MAXIMUM_ENTRIES_PER_GROUP
            || key.len() > Limits::MAXIMUM_NAME_BYTES
            || key.is_empty()
            || key.chars().any(char::is_control)
        {
            truncated = true;
            return;
        }
        let item = entry(key, value);
        truncated |= item.truncated;
        entries.push(item);
    };
    match value {
        Value::Object(object) => {
            for (key, val) in object {
                append(key, val)
            }
        }
        Value::Array(array) => {
            for (index, val) in array.into_iter().enumerate() {
                append(index.to_string(), val)
            }
        }
        scalar => append(item.source.clone(), scalar),
    }
    let group = AppDataGroup { name: item.source, entries, truncated };
    Ok(AppDataContent::KeyValue { groups: vec![group], truncated, note: None })
}

fn tables(item: &Content) -> TrailResult<&[String]> {
    let names = item
        .tables
        .as_deref()
        .filter(|names| names.len() <= Limits::MAXIMUM_TABLES)
        .ok_or_else(|| invalid_reply("app_data_tables"))?;
    let mut seen = HashSet::new();
    if item.kind != "sqlite"
        || item.text.is_some()
        || names.iter().any(|name| {
            AppDataContract::validate_table(name).is_err()
                || !seen.insert(name)
                || name.to_ascii_lowercase().starts_with("sqlite_")
        })
    {
        return Err(invalid_reply("app_data_tables"));
    }
    Ok(names)
}

pub(super) async fn content(inner: &Inner, id: &str) -> TrailResult<AppDataContent> {
    let mut item = open(inner, id).await?;
    if item.kind == "sqlite" {
        let names = tables(&item)?;
        let tables = names
            .iter()
            .map(|name| AppDataTable {
                name: name.clone(),
                row_count: 0,
                row_count_is_lower_bound: true,
                is_internal: false,
            })
            .collect();
        return Ok(AppDataContent::Tables { tables, note: None, truncated: false });
    }
    let text = item.text.take().filter(|_| item.tables.is_none()).ok_or_else(|| invalid_reply("app_data_content"))?;
    file(item, text)
}

pub(super) async fn table(inner: &Inner, request: &AppDataReadTableRequest) -> TrailResult<AppDataTablePage> {
    let offset = request.offset;
    if !(0..=100_000).contains(&offset) {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "The app supports table offsets up to 100000.")
            .detail("field", "offset"));
    }
    let item = open(inner, &request.source_id).await?;
    if !tables(&item)?.contains(&request.table) {
        return Err(missing());
    }
    // One page is one consistent snapshot. Do not combine rows from different snapshots.
    let limit = request.limit.min(50);
    let page: Page =
        read(inner, "data_table", json!({"source":item.source,"table":request.table,"limit":limit,"offset":offset}))
            .await?;
    if page.source != item.source || page.table != request.table || page.offset != offset {
        return Err(invalid_reply("app_data_page"));
    }
    page.finish(limit)
}

impl Page {
    fn finish(self, limit: i64) -> TrailResult<AppDataTablePage> {
        if self.rows.len() as i64 > limit
            || self.columns.len() > Limits::MAXIMUM_COLUMNS
            || self.columns.iter().any(|column| column.len() > Limits::MAXIMUM_NAME_BYTES)
            || self.rows.iter().any(|row| row.len() != self.columns.len())
            || self.more && self.rows.is_empty()
        {
            return Err(invalid_reply("app_data_rows"));
        }
        if self.rows.is_empty() && self.offset > 0 {
            return Err(missing());
        }
        let mut truncated = false;
        let mut transform = |cell: Value| -> TrailResult<String> {
            if cell.is_array()
                || (cell.is_object()
                    && (cell["bytes"].as_u64().is_none() || cell.as_object().is_none_or(|o| o.len() != 1)))
            {
                return Err(invalid_reply("app_data_cell"));
            }
            truncated |= cell.is_object();
            let text = text_value(cell);
            if text.len() > Limits::MAXIMUM_CELL_BYTES {
                return Err(invalid_reply("app_data_cell"));
            }
            Ok(text)
        };
        let total_rows = self.offset + self.rows.len() as i64 + i64::from(self.more);
        let rows = self
            .rows
            .into_iter()
            .map(|row| row.into_iter().map(&mut transform).collect::<TrailResult<Vec<_>>>())
            .collect::<TrailResult<Vec<_>>>()?;
        Ok(AppDataTablePage {
            columns: self.columns,
            rows,
            total_rows,
            total_rows_is_lower_bound: self.more,
            offset: self.offset,
            truncated,
            note: None,
        })
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn app_data_ids_cannot_cross_a_relaunch_or_reference_the_host() {
        let mut item = Source { source: "Documents/card.json".into(), kind: "json".into() };
        let id = item.describe("one").unwrap().source_id;
        AppDataContract::validate_source_id(&id).unwrap();
        assert_ne!(id, item.describe("two").unwrap().source_id);
        assert!(!id.contains("card"));
        for name in ["/tmp/outside.json", "Documents/../outside.json", "Library/Caches/test.json", "Documents/.hidden"]
        {
            item.source = name.into();
            assert!(item.describe("one").is_err());
        }
    }

    #[test]
    fn table_pages_only_claim_a_total_at_the_end() {
        let page = |more: bool| Page {
            source: "items".into(),
            table: "items".into(),
            columns: vec!["id".into(), "text".into()],
            rows: vec![vec![json!(2), json!({"bytes":1024})]],
            offset: 1,
            more,
        };
        let open = page(true).finish(1).unwrap();
        assert_eq!(open.total_rows, 3);
        assert!(open.total_rows_is_lower_bound && open.truncated);
        let last = page(false).finish(1).unwrap();
        assert!(!last.total_rows_is_lower_bound);
        assert_eq!(last.total_rows, 2);
    }
}
