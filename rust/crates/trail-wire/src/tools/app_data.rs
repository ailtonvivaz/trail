//! App data: the sources of an app, their content and table pages.

use trail_api as api;
use trail_base::TrailResult;
use trail_diagnostics::{
    AppDataContent, AppDataContentResult, AppDataGroup, AppDataSource, AppDataSourceKind, AppDataSourceListResult,
    AppDataTable, AppDataTableResult,
};

use crate::core::{exact_int, metadata};

same_names!(fn source_kind(AppDataSourceKind) -> api::AppDataSourceKind {
    UserDefaults, AsyncStorage, Sqlite, Room, CoreData, Mmkv, File,
});

pub fn app_data_sources(
    source: &AppDataSourceListResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AppDataSourcesResponse> {
    Ok(api::AppDataSourcesResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        application_id: source.application_id.clone(),
        sources: source.sources.iter().map(app_data_source).collect(),
        note: source.note.clone(),
        truncated: source.truncated,
        metadata: metadata(correlation_id, version),
    })
}

pub fn app_data_content(
    source: &AppDataContentResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AppDataContentResponse> {
    let (kind, groups, tables, note, truncated) = match &source.content {
        AppDataContent::KeyValue { groups, note, truncated } => (
            api::AppDataContentKind::KeyValue,
            groups.iter().map(app_data_group).collect(),
            Vec::new(),
            note,
            *truncated,
        ),
        AppDataContent::Tables { tables, note, truncated } => {
            (api::AppDataContentKind::Tables, Vec::new(), tables.iter().map(app_data_table).collect(), note, *truncated)
        }
    };
    Ok(api::AppDataContentResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        application_id: source.application_id.clone(),
        source_id: source.source_id.clone(),
        kind,
        groups,
        tables,
        note: note.clone(),
        truncated,
        metadata: metadata(correlation_id, version),
    })
}

pub fn app_data_table_page(
    source: &AppDataTableResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::AppDataTableResponse> {
    Ok(api::AppDataTableResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        application_id: source.application_id.clone(),
        source_id: source.source_id.clone(),
        table: source.table.clone(),
        columns: source.page.columns.clone(),
        rows: source.page.rows.clone(),
        total_rows: source.page.total_rows,
        total_rows_is_lower_bound: source.page.total_rows_is_lower_bound.then_some(true),
        offset: source.page.offset,
        truncated: source.page.truncated,
        note: source.page.note.clone(),
        metadata: metadata(correlation_id, version),
    })
}

fn app_data_source(source: &AppDataSource) -> api::AppDataSource {
    api::AppDataSource {
        kind: source_kind(source.kind),
        name: source.name.clone(),
        source_id: source.source_id.clone(),
    }
}

fn app_data_group(source: &AppDataGroup) -> api::AppDataGroup {
    api::AppDataGroup {
        name: source.name.clone(),
        entries: source
            .entries
            .iter()
            .map(|entry| api::AppDataEntry {
                key: entry.key.clone(),
                value: entry.value.clone(),
                r#type: entry.value_type.clone(),
                truncated: entry.truncated,
            })
            .collect(),
        truncated: source.truncated,
    }
}

fn app_data_table(source: &AppDataTable) -> api::AppDataTable {
    api::AppDataTable {
        name: source.name.clone(),
        row_count: source.row_count,
        row_count_is_lower_bound: source.row_count_is_lower_bound.then_some(true),
        internal: source.is_internal,
    }
}
