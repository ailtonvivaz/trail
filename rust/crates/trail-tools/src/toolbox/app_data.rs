use super::{ToolSessionContext, TrailToolbox};
use std::collections::HashSet;
use std::sync::Arc;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    AppDataChangeObserving, AppDataContent, AppDataContentResult, AppDataContract, AppDataLimits,
    AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest, AppDataSourceListPayload,
    AppDataSourceListResult, AppDataTablePage, AppDataTableResult, AppDataToolProvider,
    app_data_observation_unavailable,
};
use trail_session::DeviceSessionAccess;

type AppData = dyn AppDataToolProvider<ToolSessionContext>;
type ObservedAppData = dyn AppDataChangeObserving<ToolSessionContext>;

impl TrailToolbox {
    pub async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AppDataSourceListResult> {
        let context = ToolSessionContext::new(access);
        let (provider_id, provider) = self.app_data_provider(&context)?;
        let payload = provider.list_app_data_sources(request, &context).await?;
        validate_sources(&payload, &provider_id)?;
        Ok(AppDataSourceListResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            application_id: request.application_id.clone(),
            sources: payload.sources,
            note: payload.note,
            truncated: payload.truncated,
        })
    }

    pub async fn read_app_data_content(
        &self,
        request: &AppDataReadContentRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AppDataContentResult> {
        let context = ToolSessionContext::new(access);
        let (provider_id, provider) = self.app_data_provider(&context)?;
        let content = provider.read_app_data_content(request, &context).await?;
        validate_content(&content, &provider_id)?;
        Ok(AppDataContentResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            application_id: request.application_id.clone(),
            source_id: request.source_id.clone(),
            content,
        })
    }

    pub async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AppDataTableResult> {
        let context = ToolSessionContext::new(access);
        let (provider_id, provider) = self.app_data_provider(&context)?;
        let page = provider.read_app_data_table(request, &context).await?;
        validate_page(&page, request, &provider_id)?;
        Ok(AppDataTableResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            application_id: request.application_id.clone(),
            source_id: request.source_id.clone(),
            table: request.table.clone(),
            page,
        })
    }

    /// Opens the provider's App Data change signal for `application_id`. A provider without one
    /// answers `capability_unavailable`: the observer then re-reads on its safety interval only.
    pub async fn observe_app_data_changes(
        &self,
        application_id: &str,
        source_id: Option<&str>,
        access: &DeviceSessionAccess,
    ) -> TrailResult<EventStream<()>> {
        AppDataContract::validate_application_id(application_id)?;
        let context = ToolSessionContext::new(access);
        let (_, observing) =
            self.tool::<ObservedAppData>(&context, |base| app_data_observation_unavailable(base.provider_id()))?;
        observing.app_data_changes(application_id, source_id, &context).await
    }

    fn app_data_provider(&self, context: &ToolSessionContext) -> TrailResult<(String, Arc<AppData>)> {
        let (base, provider) = self.tool::<AppData>(context, |base| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, "The Tool provider does not implement App Data.")
                .detail("providerId", base.provider_id())
                .detail("capability", "appData")
        })?;
        Ok((base.provider_id().to_owned(), provider))
    }
}

fn validate_sources(payload: &AppDataSourceListPayload, provider_id: &str) -> TrailResult<()> {
    if payload.sources.len() > AppDataLimits::MAXIMUM_SOURCES {
        return Err(invalid(provider_id, "sources", "App Data provider returned too many sources."));
    }
    validate_note(payload.note.as_deref(), provider_id)?;
    let mut source_ids = HashSet::new();
    for source in &payload.sources {
        AppDataContract::validate_source_id(&source.source_id)?;
        if source.name.len() > AppDataLimits::MAXIMUM_NAME_BYTES || !source_ids.insert(source.source_id.as_str()) {
            return Err(invalid(
                provider_id,
                "sources",
                "App Data provider returned invalid or duplicate source metadata.",
            ));
        }
    }
    Ok(())
}

fn validate_content(content: &AppDataContent, provider_id: &str) -> TrailResult<()> {
    match content {
        AppDataContent::KeyValue { groups, note, .. } => {
            if groups.len() > AppDataLimits::MAXIMUM_GROUPS {
                return Err(invalid(provider_id, "groups", "App Data provider returned too many groups."));
            }
            validate_note(note.as_deref(), provider_id)?;
            for group in groups {
                if group.name.len() > AppDataLimits::MAXIMUM_NAME_BYTES
                    || group.entries.len() > AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP
                {
                    return Err(invalid(provider_id, "entries", "App Data provider returned an oversized group."));
                }
                let oversized = group.entries.iter().any(|entry| {
                    entry.key.len() > AppDataLimits::MAXIMUM_NAME_BYTES
                        || entry.value.len() > AppDataLimits::MAXIMUM_CELL_BYTES
                });
                if oversized {
                    return Err(invalid(provider_id, "entry", "App Data provider returned an oversized entry."));
                }
            }
        }
        AppDataContent::Tables { tables, note, .. } => {
            if tables.len() > AppDataLimits::MAXIMUM_TABLES {
                return Err(invalid(provider_id, "tables", "App Data provider returned too many tables."));
            }
            validate_note(note.as_deref(), provider_id)?;
            if tables
                .iter()
                .any(|table| table.row_count < 0 || table.name.len() > AppDataLimits::MAXIMUM_NAME_BYTES)
            {
                return Err(invalid(provider_id, "table", "App Data provider returned invalid table metadata."));
            }
        }
    }
    Ok(())
}

fn validate_page(page: &AppDataTablePage, request: &AppDataReadTableRequest, provider_id: &str) -> TrailResult<()> {
    let coherent = page.offset == request.offset
        && page.total_rows >= 0
        && page.columns.len() <= AppDataLimits::MAXIMUM_COLUMNS
        && i64::try_from(page.rows.len()).is_ok_and(|rows| rows <= request.limit)
        && page.rows.iter().all(|row| {
            row.len() == page.columns.len() && row.iter().all(|cell| cell.len() <= AppDataLimits::MAXIMUM_CELL_BYTES)
        });
    if !coherent {
        return Err(invalid(provider_id, "page", "App Data provider returned an invalid table page."));
    }
    validate_note(page.note.as_deref(), provider_id)
}

fn validate_note(note: Option<&str>, provider_id: &str) -> TrailResult<()> {
    if note.is_some_and(|note| note.len() > AppDataLimits::MAXIMUM_NOTE_BYTES) {
        return Err(invalid(provider_id, "note", "App Data provider returned an oversized note."));
    }
    Ok(())
}

fn invalid(provider_id: &str, field: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("providerId", provider_id).detail("field", field)
}
