//! The rest of the Mac's own daemon: Captures, crashes, logs, App Data, the Network capture and
//! its proxy, location, React Native, permissions, biometrics and the clipboard.

use std::path::Path;
use std::time::Duration;

use trail_api as api;
use trail_client_models::{
    AppDataClientContract, AppDataContentResult, AppDataSourceList, AppDataTableResult, AppPermissionsResult,
    BiometricEnrollmentResult, BiometricMatchResult, BiometricPromptResult, CaptureDeleteResult, CaptureExportOptions,
    CaptureExportResult, CaptureImportResult, CaptureListResult, CaptureReference, CaptureResult, CaptureSoundAdvice,
    CaptureSoundAdviceKind, CaptureVideoSound, CaptureView, ClipboardContract, ClipboardReadResult,
    ClipboardWriteResult, CrashDeleteResult, CrashDeletion, CrashExportResult, CrashListQuery, CrashListResult,
    CrashReadResult, LocationCoordinates, LocationMutation, LocationMutationResult, LocationPlace, LogArchiveExport,
    LogBackfillContract, LogBackfillResult, LogBackfillScope, NetworkFlowQueryFilter, NetworkFlowQueryResult,
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationResult, NetworkProxyProbeResult,
    NetworkTrafficState, PerformanceSample, PermissionContract, PermissionKind, PermissionStatus, ReactNativeStatus,
};
use trail_logging::{Area, LogValue, Logger};

use super::{Refusal, invalid_argument, mapped, protocol_mismatch, send, validate_resolved_device_id};
use crate::wire::LONG_REQUEST_TIMEOUT;
use crate::{TrailClient, TrailClientResult};

static CAPTURE_SOUND_LOG: Logger = Logger::new(Area::Client, "capture-sound");

/// The sound note is a courtesy: both reads together get this long, and the capture goes on
/// without it.
const SOUND_ADVICE_TIMEOUT: Duration = Duration::from_millis(1_500);

impl TrailClient {
    pub async fn capture_full_page_image(&self, device_id: &str) -> TrailClientResult<CaptureResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::CaptureStartRequest {
            device_id: device_id.to_owned(),
            kind: api::CaptureKind::Image,
            full_page: Some(true),
            application_id: None,
            device_sound: None,
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        mapped(send!(self, start_capture, request))
    }

    pub async fn start_capture(
        &self,
        device_id: &str,
        kind: api::CaptureKind,
        application_id: Option<&str>,
        device_sound: Option<bool>,
    ) -> TrailClientResult<CaptureResult> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            self.validate_application_identity(application_id)?;
        }
        let video = kind == api::CaptureKind::Video;
        let request = api::CaptureStartRequest {
            full_page: None,
            device_id: device_id.to_owned(),
            kind,
            application_id: application_id.map(str::to_owned),
            device_sound: device_sound.filter(|_| video),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let result: CaptureResult = mapped(send!(self, start_capture, request))?;
        if !video {
            return Ok(result);
        }
        let advice = self.start_sound_advice(device_id, device_sound).await;
        Ok(result.with_sound_advice(advice))
    }

    async fn start_sound_advice(&self, device_id: &str, override_sound: Option<bool>) -> Vec<CaptureSoundAdvice> {
        let decide = async {
            let asked = match override_sound {
                Some(asked) => asked,
                None => self.capture_settings().await?.records_device_sound,
            };
            if asked {
                return TrailClientResult::Ok(Vec::new());
            }
            let reader = self.screen_reader_state(device_id, None).await?.state;
            Ok(if reader.enabled {
                vec![CaptureSoundAdvice {
                    kind: CaptureSoundAdviceKind::ScreenReaderSpeechNotRecorded,
                    reader: Some(reader.display_name().to_owned()),
                }]
            } else {
                Vec::new()
            })
        };
        let cause = match tokio::time::timeout(SOUND_ADVICE_TIMEOUT, decide).await {
            Ok(Ok(advice)) => return advice,
            Ok(Err(error)) => error.to_string(),
            Err(_) => "capture_sound_note_timed_out".to_owned(),
        };
        CAPTURE_SOUND_LOG.debug("Sound note at video start not decided", &[("error", LogValue::private(&cause))]);
        Vec::new()
    }

    pub async fn stop_capture(&self, capture_id: &str) -> TrailClientResult<CaptureResult> {
        validate_capture_id(capture_id)?;
        let request = api::CaptureStopRequest { capture_id: capture_id.to_owned() };
        let result: CaptureResult = mapped(send!(self, stop_capture, request))?;
        let advice = stop_sound_advice(result.capture.video.as_ref().map(|video| &video.sound));
        Ok(if advice.is_empty() { result } else { result.with_sound_advice(advice) })
    }

    /// Adds what the viewer showed to the device's recording; answers how many views were kept.
    pub async fn append_capture_views(&self, device_id: &str, views: &[CaptureView]) -> TrailClientResult<i64> {
        self.validate_operation_identity(device_id)?;
        if views.is_empty() {
            return Ok(0);
        }
        let request =
            api::CaptureViewsRequest { device_id: device_id.to_owned(), views: views.iter().map(Into::into).collect() };
        Ok(send!(self, append_capture_views, request).accepted)
    }

    pub async fn export_capture(
        &self,
        reference: &CaptureReference,
        options: CaptureExportOptions,
    ) -> TrailClientResult<CaptureExportResult> {
        validate_capture_reference(reference)?;
        let export_id = options.export_id.clone().unwrap_or_else(|| uuid::Uuid::new_v4().to_string().to_uppercase());
        let request = options.wire_request(reference, &export_id);
        let result: CaptureExportResult = mapped(send!(self, export_capture, request))?;
        let other = result
            .export
            .export_id
            .as_ref()
            .is_some_and(|returned| uuid::Uuid::parse_str(returned).ok() != uuid::Uuid::parse_str(&export_id).ok());
        if other {
            return Err(protocol_mismatch("The reply belongs to a different export."));
        }
        Ok(result)
    }

    pub async fn read_capture(&self, reference: &CaptureReference) -> TrailClientResult<CaptureResult> {
        validate_capture_reference(reference)?;
        mapped(send!(self, read_capture, reference.into()))
    }

    pub async fn import_capture(&self, path: &str) -> TrailClientResult<CaptureImportResult> {
        validate_capture_reference(&CaptureReference::Path(path.to_owned()))?;
        mapped(send!(self, import_capture, api::CaptureImportRequest { path: path.to_owned() }))
    }

    pub async fn delete_captures(&self, capture_ids: &[String]) -> TrailClientResult<CaptureDeleteResult> {
        for capture_id in capture_ids {
            validate_capture_id(capture_id)?;
        }
        if capture_ids.is_empty() {
            return Err(invalid_argument("At least one Capture id is required."));
        }
        let request = api::CaptureDeleteRequest { capture_ids: capture_ids.to_vec() };
        Ok(send!(self, delete_captures, request).into())
    }

    pub async fn list_captures(
        &self,
        device_id: Option<&str>,
        kind: Option<api::CaptureKind>,
    ) -> TrailClientResult<CaptureListResult> {
        if let Some(device_id) = device_id {
            self.validate_operation_identity(device_id)?;
        }
        let request = api::CaptureListRequest { device_id: device_id.map(str::to_owned), kind };
        mapped(send!(self, list_captures, request))
    }

    pub async fn list_crashes(&self, query: CrashListQuery) -> TrailClientResult<CrashListResult> {
        if let Some(device_id) = &query.device_id {
            self.validate_operation_identity(device_id)?;
        }
        if let Some(limit) = query.limit.filter(|limit| !(1..=1_000).contains(limit)) {
            return Err(
                invalid_argument("A crash listing limit is between 1 and 1000.").detail("limit", limit.to_string())
            );
        }
        mapped(send!(self, list_crashes, query.into()))
    }

    /// Reads a crash; `wait` holds the answer until its report is written.
    pub async fn read_crash(
        &self,
        reference: &str,
        detail: api::CrashDetail,
        wait: Option<Duration>,
    ) -> TrailClientResult<CrashReadResult> {
        validate_crash_reference(reference)?;
        let wait_milliseconds = wait.map(crash_wait_milliseconds).transpose()?;
        let request = api::CrashReadRequest { crash_id: reference.to_owned(), detail: Some(detail), wait_milliseconds };
        let waits = wait_milliseconds.is_some_and(|wait| wait > 0);
        let answer = self
            .call(|wire| {
                let request = &request;
                async move {
                    let wire = if waits { wire.with_timeout(LONG_REQUEST_TIMEOUT) } else { wire };
                    wire.read_crash(request).await
                }
            })
            .await?;
        mapped(answer)
    }

    pub async fn export_crash(&self, reference: &str, directory: &str) -> TrailClientResult<CrashExportResult> {
        validate_crash_reference(reference)?;
        if !Path::new(directory).is_absolute() {
            return Err(invalid_argument("The export folder must be an absolute path.").detail("directory", directory));
        }
        let request = api::CrashExportRequest { crash_id: reference.to_owned(), directory: directory.to_owned() };
        mapped(send!(self, export_crash, request))
    }

    pub async fn delete_crashes(&self, deletion: CrashDeletion) -> TrailClientResult<CrashDeleteResult> {
        match &deletion {
            CrashDeletion::Ids(ids) => {
                if ids.is_empty() {
                    return Err(invalid_argument("At least one crash id is required."));
                }
                for id in ids {
                    validate_crash_reference(id)?;
                }
            }
            CrashDeletion::Matching { device_id, .. } => {
                if let Some(device_id) = device_id {
                    self.validate_operation_identity(device_id)?;
                }
            }
        }
        mapped(send!(self, delete_crashes, deletion.into()))
    }

    pub async fn read_log_backfill(
        &self,
        device_id: &str,
        scope: api::LogBackfillScope,
        application_id: Option<&str>,
        limit: i64,
        lookback_seconds: i64,
        source: Option<api::LogSource>,
    ) -> TrailClientResult<LogBackfillResult> {
        self.validate_operation_identity(device_id)?;
        let requested = model_scope(scope)?;
        LogBackfillContract::validate_request(requested, application_id, limit, lookback_seconds)
            .map_err(Refusal::into_client)?;
        let request = api::LogBackfillRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            scope,
            application_id: application_id.map(str::to_owned),
            limit,
            lookback_seconds,
            source,
        };
        let result: LogBackfillResult = mapped(send!(self, read_log_backfill, request))?;
        validate_resolved_device_id(&result.device_id, "logs.backfill")?;
        if result.scope != requested
            || result.application_id.as_deref() != application_id
            || result.limit != limit
            || result.lookback_seconds != lookback_seconds
        {
            return Err(protocol_mismatch("The daemon returned log backfill for a different request."));
        }
        Ok(result)
    }

    pub async fn export_log_archive(
        &self,
        device_id: &str,
        lookback_seconds: Option<i64>,
        destination_directory: &str,
    ) -> TrailClientResult<LogArchiveExport> {
        self.validate_operation_identity(device_id)?;
        if lookback_seconds.is_some_and(|seconds| seconds < 1) {
            return Err(invalid_argument("The log archive lookback must be at least one second.")
                .detail("field", "lookbackSeconds"));
        }
        if !Path::new(destination_directory).is_absolute() {
            return Err(invalid_argument("The log archive destination must be an absolute directory path.")
                .detail("field", "destinationDirectory"));
        }
        let request = api::LogArchiveExportRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            lookback_seconds,
            destination_directory: destination_directory.to_owned(),
        };
        mapped(send!(self, export_log_archive, request))
    }

    pub async fn sample_performance(
        &self,
        device_id: &str,
        application_id: Option<&str>,
        process_id: Option<i64>,
    ) -> TrailClientResult<PerformanceSample> {
        self.validate_operation_identity(device_id)?;
        if let Some(application_id) = application_id {
            LogBackfillContract::validate_request(LogBackfillScope::Application, Some(application_id), 1, 1)
                .map_err(Refusal::into_client)?;
        }
        if process_id.is_some_and(|process| process <= 0) {
            return Err(invalid_argument("A performance process ID must be positive.").detail("field", "processId"));
        }
        let request = api::PerformanceSampleRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.map(str::to_owned),
            process_id,
        };
        let result: PerformanceSample = mapped(send!(self, sample_performance, request))?;
        validate_resolved_device_id(&result.device_id, "performance.sample")?;
        if application_id.is_some() && result.application_id.as_deref() != application_id {
            return Err(protocol_mismatch("The daemon returned a performance sample for a different request."));
        }
        Ok(result)
    }

    pub async fn list_app_data_sources(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<AppDataSourceList> {
        self.validate_app_data(device_id, application_id)?;
        let request = api::AppDataSourcesRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.to_owned(),
        };
        let result: AppDataSourceList = mapped(send!(self, list_app_data_sources, request))?;
        check_app_data(&result.device_id, result.application_id == application_id)?;
        Ok(result)
    }

    pub async fn read_app_data_content(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
    ) -> TrailClientResult<AppDataContentResult> {
        self.validate_app_data(device_id, application_id)?;
        AppDataClientContract::validate_source_id(source_id).map_err(Refusal::into_client)?;
        let request = api::AppDataContentRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.to_owned(),
            source_id: source_id.to_owned(),
        };
        let result: AppDataContentResult = mapped(send!(self, read_app_data_content, request))?;
        check_app_data(&result.device_id, result.application_id == application_id && result.source_id == source_id)?;
        Ok(result)
    }

    #[allow(clippy::too_many_arguments, reason = "one argument for each part of a table page")]
    pub async fn read_app_data_table(
        &self,
        device_id: &str,
        application_id: &str,
        source_id: &str,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailClientResult<AppDataTableResult> {
        self.validate_app_data(device_id, application_id)?;
        AppDataClientContract::validate_source_id(source_id).map_err(Refusal::into_client)?;
        AppDataClientContract::validate_table(table, offset, limit).map_err(Refusal::into_client)?;
        let request = api::AppDataTableRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.to_owned(),
            source_id: source_id.to_owned(),
            table: table.to_owned(),
            offset,
            limit,
            include_internal,
        };
        let result: AppDataTableResult = mapped(send!(self, read_app_data_table, request))?;
        let same = result.application_id == application_id
            && result.source_id == source_id
            && result.table == table
            && result.offset == offset
            && usize::try_from(limit).is_ok_and(|limit| result.rows.len() <= limit);
        check_app_data(&result.device_id, same)?;
        Ok(result)
    }

    fn validate_app_data(&self, device_id: &str, application_id: &str) -> TrailClientResult<()> {
        self.validate_operation_identity(device_id)?;
        AppDataClientContract::validate_application_id(application_id).map_err(Refusal::into_client)
    }

    pub async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: &NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::NetworkProxyConfigurationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            host: configuration.host.clone(),
            port: configuration.port,
            ca_certificate_path: configuration.ca_certificate_path.clone(),
            traffic_id: configuration.traffic_id.clone(),
            application_id: configuration.application_id.clone(),
        };
        let result: NetworkProxyConfigurationResult = mapped(send!(self, configure_network_proxy, request))?;
        validate_resolved_device_id(&result.device_id, "network.configure")?;
        Ok(result)
    }

    pub async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::NetworkProxyClearRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let result: NetworkProxyClearResult = mapped(send!(self, clear_network_proxy, request))?;
        validate_resolved_device_id(&result.device_id, "network.clear")?;
        Ok(result)
    }

    pub async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        self.validate_operation_identity(device_id)?;
        NetworkProxyConfiguration::new(NetworkProxyConfiguration::LOCAL_HOST, 1, None, traffic_id, application_id)
            .map_err(Refusal::into_client)?;
        let request = api::NetworkProxyProbeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            traffic_id: traffic_id.to_owned(),
            application_id: application_id.to_owned(),
        };
        let result: NetworkProxyProbeResult = mapped(send!(self, probe_network_proxy, request))?;
        validate_resolved_device_id(&result.device_id, "network.probe")?;
        Ok(result)
    }

    pub async fn start_network_traffic(
        &self,
        device_id: &str,
        application_id: &str,
        traffic_id: Option<&str>,
    ) -> TrailClientResult<NetworkTrafficState> {
        self.validate_operation_identity(device_id)?;
        self.validate_application_identity(application_id)?;
        if let Some(traffic_id) = traffic_id {
            validate_network_traffic_identity(traffic_id)?;
        }
        let request = api::NetworkTrafficStartRequest {
            javascript_only: None,
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.to_owned(),
            traffic_id: traffic_id.map(str::to_owned),
        };
        let state: NetworkTrafficState = mapped(send!(self, start_network_traffic, request))?;
        validate_resolved_device_id(&state.device_id, "network.capture.start")?;
        if state.application_id.as_deref() != Some(application_id)
            || traffic_id.is_some_and(|traffic_id| state.traffic_id.as_deref() != Some(traffic_id))
        {
            return Err(protocol_mismatch("The daemon returned a Network capture for a different request."));
        }
        Ok(state)
    }

    pub async fn network_traffic_state(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        mapped(self.network_traffic_state_response(device_id).await?)
    }

    /// The state as the daemon sends it, which is what its observation yields too.
    pub(super) async fn network_traffic_state_response(
        &self,
        device_id: &str,
    ) -> TrailClientResult<api::NetworkTrafficStateResponse> {
        self.validate_operation_identity(device_id)?;
        let request = self.traffic_request(device_id);
        let state = send!(self, get_network_traffic_state, request);
        validate_resolved_device_id(&state.device_id, "network.capture.state")?;
        Ok(state)
    }

    pub async fn stop_network_traffic(&self, device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        self.validate_operation_identity(device_id)?;
        let request = self.traffic_request(device_id);
        let state: NetworkTrafficState = mapped(send!(self, stop_network_traffic, request))?;
        validate_resolved_device_id(&state.device_id, "network.capture.stop")?;
        Ok(state)
    }

    fn traffic_request(&self, device_id: &str) -> api::NetworkTrafficDeviceRequest {
        api::NetworkTrafficDeviceRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        }
    }

    #[allow(clippy::too_many_arguments, reason = "one argument for each part of the query")]
    pub async fn query_network_flows(
        &self,
        device_id: Option<&str>,
        traffic_id: &str,
        operation: api::NetworkFlowQueryOperation,
        flow_id: Option<&str>,
        limit: i64,
        filter: NetworkFlowQueryFilter,
    ) -> TrailClientResult<NetworkFlowQueryResult> {
        if let Some(device_id) = device_id {
            self.validate_operation_identity(device_id)?;
        }
        validate_network_traffic_identity(traffic_id)?;
        filter.validate().map_err(Refusal::into_client)?;
        let list = operation == api::NetworkFlowQueryOperation::List;
        if !(1..=100).contains(&limit) || list != flow_id.is_none() || !(list || filter.is_empty()) {
            return Err(invalid_argument("Network flow query arguments do not match the selected operation."));
        }
        if let Some(flow_id) = flow_id {
            validate_network_traffic_identity(flow_id)?;
        }
        let request = api::NetworkFlowQueryRequest {
            device_id: device_id.map(str::to_owned),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            traffic_id: traffic_id.to_owned(),
            operation,
            flow_id: flow_id.map(str::to_owned),
            limit: Some(limit),
            host: filter.host,
            method: filter.method,
            status: filter.status,
            route: filter.route,
        };
        let result: NetworkFlowQueryResult = mapped(send!(self, query_network_flows, request))?;
        if result.traffic_id != traffic_id || result.operation.as_str() != operation.as_str() {
            return Err(protocol_mismatch("The daemon returned a mismatched Network flow query."));
        }
        Ok(result)
    }

    pub async fn set_location(
        &self,
        device_id: &str,
        latitude: f64,
        longitude: f64,
        place: Option<&LocationPlace>,
    ) -> TrailClientResult<LocationMutationResult> {
        self.validate_operation_identity(device_id)?;
        LocationCoordinates::new(latitude, longitude).map_err(Refusal::into_client)?;
        let request = api::SetLocationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            latitude,
            longitude,
            place: place.map(Into::into),
        };
        let result = location_mutation(send!(self, set_location, request))?;
        let same = result.mutation == LocationMutation::Set
            && result.coordinates.is_some_and(|set| set.latitude == latitude && set.longitude == longitude);
        confirmed_location(result, same)
    }

    pub async fn clear_location(&self, device_id: &str) -> TrailClientResult<LocationMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.tool_request(device_id);
        let result = location_mutation(send!(self, clear_location, request))?;
        let same = result.mutation == LocationMutation::Clear && result.coordinates.is_none();
        confirmed_location(result, same)
    }

    pub async fn react_native_status(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.validate_operation_identity(device_id)?;
        let request = self.react_native_request(device_id, application_id);
        let status: ReactNativeStatus = mapped(send!(self, get_react_native_status, request))?;
        validate_resolved_device_id(&status.device_id, "reactNative.status")?;
        Ok(status)
    }

    pub async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.validate_operation_identity(device_id)?;
        let request = self.react_native_request(device_id, application_id);
        let status: ReactNativeStatus = mapped(send!(self, reconnect_react_native, request))?;
        validate_resolved_device_id(&status.device_id, "reactNative.reconnect")?;
        Ok(status)
    }

    fn react_native_request(&self, device_id: &str, application_id: &str) -> api::ReactNativeStatusRequest {
        api::ReactNativeStatusRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            application_id: application_id.to_owned(),
        }
    }

    pub async fn list_app_permissions(
        &self,
        device_id: &str,
        bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        let request = self.permissions_request(device_id, bundle_id)?;
        permissions_of(bundle_id, send!(self, list_app_permissions, request))
    }

    pub async fn set_app_permission(
        &self,
        device_id: &str,
        bundle_id: &str,
        kind: PermissionKind,
        status: api::PermissionStatus,
    ) -> TrailClientResult<AppPermissionsResult> {
        self.permissions_request(device_id, bundle_id)?;
        let wanted = PermissionStatus::from_raw(status.as_str())
            .ok_or_else(|| invalid_argument("Permission input has no wire mapping."))?;
        let request = api::SetAppPermissionRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            bundle_id: bundle_id.to_owned(),
            kind: kind.into(),
            status,
        };
        let result = permissions_of(bundle_id, send!(self, set_app_permission, request))?;
        if !result.permissions.iter().any(|permission| permission.kind == kind && permission.status == wanted) {
            return Err(protocol_mismatch("The daemon did not confirm the requested permission state."));
        }
        Ok(result)
    }

    pub async fn reset_app_permissions(
        &self,
        device_id: &str,
        bundle_id: &str,
    ) -> TrailClientResult<AppPermissionsResult> {
        let request = self.permissions_request(device_id, bundle_id)?;
        let result = permissions_of(bundle_id, send!(self, reset_app_permissions, request))?;
        let reset = result
            .permissions
            .iter()
            .filter(|permission| !permission.settable_statuses.is_empty())
            .all(|permission| permission.status == PermissionStatus::NotDetermined);
        if !reset {
            return Err(protocol_mismatch("The daemon did not confirm the permission reset."));
        }
        Ok(result)
    }

    fn permissions_request(&self, device_id: &str, bundle_id: &str) -> TrailClientResult<api::AppPermissionsRequest> {
        self.validate_operation_identity(device_id)?;
        PermissionContract::validate_bundle_id(bundle_id).map_err(Refusal::into_client)?;
        Ok(api::AppPermissionsRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            bundle_id: bundle_id.to_owned(),
        })
    }

    pub async fn detect_biometric_prompt(&self, device_id: &str) -> TrailClientResult<BiometricPromptResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.tool_request(device_id);
        let result: BiometricPromptResult = mapped(send!(self, detect_biometric_prompt, request))?;
        validate_resolved_device_id(&result.device_id, "biometrics")?;
        Ok(result)
    }

    pub async fn biometric_enrollment(&self, device_id: &str) -> TrailClientResult<BiometricEnrollmentResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.tool_request(device_id);
        let result: BiometricEnrollmentResult = mapped(send!(self, get_biometric_enrollment, request))?;
        validate_resolved_device_id(&result.device_id, "biometrics")?;
        Ok(result)
    }

    pub async fn set_biometric_enrollment(
        &self,
        device_id: &str,
        enrolled: bool,
    ) -> TrailClientResult<BiometricEnrollmentResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::SetBiometricEnrollmentRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            enrolled,
        };
        let result: BiometricEnrollmentResult = mapped(send!(self, set_biometric_enrollment, request))?;
        validate_resolved_device_id(&result.device_id, "biometrics")?;
        if result.enrolled != enrolled {
            return Err(protocol_mismatch("The daemon did not confirm the requested biometric enrollment."));
        }
        Ok(result)
    }

    pub async fn respond_to_biometric_prompt(
        &self,
        device_id: &str,
        outcome: api::BiometricMatchOutcome,
    ) -> TrailClientResult<BiometricMatchResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::BiometricMatchRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            outcome,
        };
        let result: BiometricMatchResult = mapped(send!(self, respond_to_biometric_prompt, request))?;
        validate_resolved_device_id(&result.device_id, "biometrics")?;
        if result.outcome.as_str() != outcome.as_str() {
            return Err(protocol_mismatch("The daemon returned a different biometric outcome."));
        }
        Ok(result)
    }

    pub async fn read_clipboard(&self, device_id: &str) -> TrailClientResult<ClipboardReadResult> {
        self.validate_operation_identity(device_id)?;
        let request = self.tool_request(device_id);
        let result: ClipboardReadResult = mapped(send!(self, read_clipboard, request))?;
        validate_resolved_device_id(&result.device_id, "clipboard")?;
        Ok(result)
    }

    pub async fn write_clipboard(&self, device_id: &str, text: &str) -> TrailClientResult<ClipboardWriteResult> {
        self.validate_operation_identity(device_id)?;
        ClipboardContract::validate(text).map_err(Refusal::into_client)?;
        let request = api::ClipboardWriteRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            text: text.to_owned(),
        };
        let result: ClipboardWriteResult = mapped(send!(self, write_clipboard, request))?;
        validate_resolved_device_id(&result.device_id, "clipboard")?;
        if usize::try_from(result.byte_count).ok() != Some(text.len()) {
            return Err(protocol_mismatch("The daemon returned a different clipboard byte count."));
        }
        Ok(result)
    }
}

fn validate_network_traffic_identity(traffic_id: &str) -> TrailClientResult<()> {
    if traffic_id.is_empty() || traffic_id.len() > 255 || traffic_id != traffic_id.trim() {
        return Err(invalid_argument("The Network capture ID is invalid.").detail("field", "trafficId"));
    }
    Ok(())
}

fn model_scope(scope: api::LogBackfillScope) -> TrailClientResult<LogBackfillScope> {
    LogBackfillScope::from_raw(scope.as_str()).ok_or_else(|| invalid_argument("Unknown log scope."))
}

fn location_mutation(answer: api::LocationMutationResponse) -> TrailClientResult<LocationMutationResult> {
    let result: LocationMutationResult = mapped(answer)?;
    validate_resolved_device_id(&result.device_id, "location.mutation")?;
    Ok(result)
}

fn confirmed_location(result: LocationMutationResult, same: bool) -> TrailClientResult<LocationMutationResult> {
    if same {
        Ok(result)
    } else {
        Err(protocol_mismatch("The daemon returned a location result for a different request."))
    }
}

fn permissions_of(bundle_id: &str, answer: api::AppPermissionsResponse) -> TrailClientResult<AppPermissionsResult> {
    let result: AppPermissionsResult = mapped(answer)?;
    validate_resolved_device_id(&result.device_id, "permissions")?;
    if result.bundle_id != bundle_id {
        return Err(protocol_mismatch("The daemon returned permissions for a different request."));
    }
    Ok(result)
}

fn check_app_data(device_id: &str, same_request: bool) -> TrailClientResult<()> {
    validate_resolved_device_id(device_id, "appData")?;
    if same_request { Ok(()) } else { Err(protocol_mismatch("The daemon returned App Data for a different request.")) }
}

fn stop_sound_advice(sound: Option<&CaptureVideoSound>) -> Vec<CaptureSoundAdvice> {
    let Some(CaptureVideoSound::Unavailable { reason }) = sound else {
        return Vec::new();
    };
    let kind = match reason.as_str() {
        "permission_denied" => CaptureSoundAdviceKind::SystemAudioPermissionDenied,
        "sound_setting_off" => CaptureSoundAdviceKind::SoundSettingOff,
        _ => return Vec::new(),
    };
    vec![CaptureSoundAdvice { kind, reader: None }]
}

fn validate_crash_reference(reference: &str) -> TrailClientResult<()> {
    if reference.is_empty() {
        return Err(invalid_argument("A crash id is required."));
    }
    Ok(())
}

fn validate_capture_reference(reference: &CaptureReference) -> TrailClientResult<()> {
    match reference {
        CaptureReference::Id(capture_id) => validate_capture_id(capture_id),
        CaptureReference::Path(path) if !Path::new(path).is_absolute() => {
            Err(invalid_argument("A Capture path must be absolute.").detail("path", path.as_str()))
        }
        CaptureReference::Path(_) => Ok(()),
    }
}

fn validate_capture_id(capture_id: &str) -> TrailClientResult<()> {
    if capture_id.is_empty() {
        return Err(invalid_argument("A Capture id is required."));
    }
    Ok(())
}

fn crash_wait_milliseconds(wait: Duration) -> TrailClientResult<i64> {
    let milliseconds = i64::try_from(wait.as_millis()).unwrap_or(i64::MAX);
    if milliseconds > 30_000 {
        return Err(invalid_argument("A crash read waits at most 30 seconds.")
            .detail("waitMilliseconds", milliseconds.to_string()));
    }
    Ok(milliseconds)
}
