use super::{ToolProvider, ToolSessionContext, TrailToolbox};
use std::sync::Arc;
use trail_base::{Buffering, OwnedTask, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_diagnostics::{
    LogArchiveExportRequest, LogArchiveExportResult, LogArchiveExportToolProvider, LogBackfillLimits,
    LogBackfillProviderPayload, LogBackfillRequest, LogBackfillResult, LogEntry, LogFollowProviderEvent,
    LogFollowProviderSubscription, LogFollowRequest, LogsToolProvider, Subscription, log_archive_export_unavailable,
};
use trail_react_native::ReactNativeOwnershipMarker;
use trail_session::DeviceSessionAccess;

type Logs = dyn LogsToolProvider<ToolSessionContext>;
type LogArchives = dyn LogArchiveExportToolProvider<ToolSessionContext>;

impl TrailToolbox {
    /// Reads a finite backfill for this exact Session generation.
    ///
    /// Entries stay in the provider's order: chronology belongs to the platform (timestamps can be
    /// incomplete or incomparable), so nothing here sorts, deduplicates or rewrites a line.
    pub async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<LogBackfillResult> {
        let context = ToolSessionContext::new(access);
        let (base, provider) = self.tool::<Logs>(&context, |base| {
            missing_logs(base, &context, "The Tool provider does not implement log backfill.", "backfill")
        })?;
        let payload = provider.read_log_backfill(request, &context).await?;
        validate_backfill(&payload, request, base.provider_id())?;
        let entries =
            payload.entries.into_iter().filter(|entry| !ReactNativeOwnershipMarker::is_marker(&entry.message)).collect();
        Ok(LogBackfillResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            request: request.clone(),
            entries,
            truncated: payload.truncated,
            dropped_line_count: payload.dropped_line_count,
            diagnostics: payload.diagnostics,
            coverage_start: payload.coverage_start,
        })
    }

    /// Opens a forward-only producer bound to this exact Session generation. Trail's own React
    /// Native ownership markers are left out.
    pub async fn follow_logs(
        &self,
        request: &LogFollowRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<LogFollowProviderSubscription> {
        let mut subscription = self.follow_logs_including_ownership_markers(request, access).await?;
        let (sender, events) = event_stream(Buffering::Unbounded);
        let mut source = std::mem::replace(&mut subscription.events, event_stream(Buffering::Unbounded).1);
        let output = sender.clone();
        let pump = OwnedTask::spawn(async move {
            while let Some(event) = source.next().await {
                if let Ok(LogFollowProviderEvent::Entry(entry)) = &event
                    && ReactNativeOwnershipMarker::is_marker(&entry.message)
                {
                    continue;
                }
                let failed = event.is_err();
                output.send(event);
                if failed {
                    break;
                }
            }
            output.finish();
        });
        sender.on_termination(move |_| pump.cancel());
        let subscription = Arc::new(subscription);
        Ok(Subscription::new(events, move || {
            let subscription = subscription.clone();
            async move { subscription.close().await }
        }))
    }

    /// The device's log as the provider gives it, markers included: what an ownership proof reads.
    pub(super) async fn follow_logs_including_ownership_markers(
        &self,
        request: &LogFollowRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<LogFollowProviderSubscription> {
        let context = ToolSessionContext::new(access);
        let (_, provider) = self.tool::<Logs>(&context, |base| {
            missing_logs(base, &context, "The Tool provider does not implement log follow.", "follow")
        })?;
        provider.follow_logs(request, &context).await
    }

    /// Writes the device's log archive for this exact Session generation. A provider without the
    /// capability answers `capability_unavailable` with reason `physical_unsupported`.
    pub async fn export_log_archive(
        &self,
        request: &LogArchiveExportRequest,
        access: &DeviceSessionAccess,
    ) -> TrailResult<LogArchiveExportResult> {
        let context = ToolSessionContext::new(access);
        let (base, exporter) = self.tool::<LogArchives>(&context, |base| {
            log_archive_export_unavailable(base.provider_id(), context.device_id().namespace())
        })?;
        let payload = exporter.export_log_archive(request, &context).await?;
        LogArchiveExportResult::validated(payload, base.provider_id(), &context)
    }
}

fn missing_logs(base: &dyn ToolProvider, context: &ToolSessionContext, message: &str, operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("providerId", base.provider_id())
        .detail("namespace", context.device_id().namespace().as_str())
        .detail("capability", "logs")
        .detail("operation", operation)
}

fn validate_backfill(
    payload: &LogBackfillProviderPayload,
    request: &LogBackfillRequest,
    provider_id: &str,
) -> TrailResult<()> {
    let invalid = |message: &str, field: &str| {
        TrailError::new(TrailErrorCode::InvalidArgument, message)
            .detail("providerId", provider_id)
            .detail("field", field)
    };
    if i64::try_from(payload.entries.len()).unwrap_or(i64::MAX) > request.limit {
        return Err(invalid("Log provider returned more entries than the requested limit.", "entries")
            .detail("limit", request.limit.to_string())
            .detail("actualCount", payload.entries.len().to_string()));
    }
    if payload.dropped_line_count < 0 {
        return Err(invalid("Log provider returned a negative dropped line count.", "droppedLineCount"));
    }
    if payload.truncated != (payload.dropped_line_count > 0) {
        return Err(invalid("Log provider truncation metadata is inconsistent with its dropped count.", "truncated")
            .detail("truncated", payload.truncated.to_string())
            .detail("droppedLineCount", payload.dropped_line_count.to_string()));
    }
    if payload.diagnostics.len() > LogBackfillLimits::MAXIMUM_DIAGNOSTICS {
        return Err(invalid("Log provider returned too many diagnostics.", "diagnostics")
            .detail("maximum", LogBackfillLimits::MAXIMUM_DIAGNOSTICS.to_string())
            .detail("actualCount", payload.diagnostics.len().to_string()));
    }

    let mut aggregate = 0;
    for (index, entry) in payload.entries.iter().enumerate() {
        validate_entry(entry, index, provider_id)?;
        if aggregate + entry.raw.len() > LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES {
            return Err(invalid(
                "Log provider returned more raw log bytes than the aggregate limit.",
                "aggregateRawBytes",
            )
            .detail("maximumBytes", LogBackfillLimits::MAXIMUM_AGGREGATE_RAW_BYTES.to_string())
            .detail("accumulatedBytes", aggregate.to_string())
            .detail("nextEntryBytes", entry.raw.len().to_string()));
        }
        aggregate += entry.raw.len();
    }
    Ok(())
}

fn validate_entry(entry: &LogEntry, index: usize, provider_id: &str) -> TrailResult<()> {
    let invalid = |message: &str, field: &str| {
        TrailError::new(TrailErrorCode::InvalidArgument, message)
            .detail("providerId", provider_id)
            .detail("entryIndex", index.to_string())
            .detail("field", field)
    };
    if entry.raw.is_empty() {
        return Err(invalid("Log provider returned an empty raw line.", "raw"));
    }
    let fields = [
        (Some(&entry.raw), LogBackfillLimits::MAXIMUM_RAW_LINE_BYTES, "raw"),
        (entry.source_timestamp.as_ref(), LogBackfillLimits::MAXIMUM_SOURCE_TIMESTAMP_BYTES, "sourceTimestamp"),
        (entry.source_level.as_ref(), LogBackfillLimits::MAXIMUM_SOURCE_LEVEL_BYTES, "sourceLevel"),
        (Some(&entry.message), LogBackfillLimits::MAXIMUM_MESSAGE_BYTES, "message"),
        (entry.tag.as_ref(), LogBackfillLimits::MAXIMUM_TAG_BYTES, "tag"),
        (entry.process.as_ref(), LogBackfillLimits::MAXIMUM_PROCESS_BYTES, "process"),
        (entry.subsystem.as_ref(), LogBackfillLimits::MAXIMUM_SUBSYSTEM_BYTES, "subsystem"),
        (entry.category.as_ref(), LogBackfillLimits::MAXIMUM_CATEGORY_BYTES, "category"),
    ];
    for (value, maximum, field) in fields {
        let actual = value.map_or(0, String::len);
        if actual > maximum {
            return Err(invalid("Log provider returned an oversized entry field.", field)
                .detail("maximumBytes", maximum.to_string())
                .detail("actualBytes", actual.to_string()));
        }
    }
    if entry.process_id.is_some_and(|id| id < 0) {
        return Err(invalid("Log provider returned a negative process identifier.", "processId"));
    }
    if entry.thread_id.is_some_and(|id| id < 0) {
        return Err(invalid("Log provider returned a negative thread identifier.", "threadId"));
    }
    Ok(())
}
