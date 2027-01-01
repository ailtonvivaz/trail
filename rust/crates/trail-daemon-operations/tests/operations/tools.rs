//! The device's tools, answered by a provider of the test.

use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use serde_json::json;
use trail_base::{Capabilities, CapabilityRequest, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_diagnostics::{
    AppDataContent, AppDataEntry, AppDataGroup, AppDataListSourcesRequest, AppDataReadContentRequest,
    AppDataReadTableRequest, AppDataSource, AppDataSourceKind, AppDataSourceListPayload, AppDataTablePage,
    AppDataToolProvider, LogBackfillProviderPayload, LogBackfillRequest, LogBackfillScope, LogEntry, LogSeverity,
    LogsToolProvider,
};
use trail_tools::{
    ClipboardContract, ClipboardToolProvider, ToolCapabilityAvailability, ToolCapabilityId, ToolCapabilityStatus,
    ToolOperationAvailability, ToolProvider, ToolSessionContext,
};

use crate::support::{APPLICATION, CORRELATION, DEVICE, Daemon, client};

/// What one log read was asked, and in which Session.
#[derive(Debug, Clone, PartialEq)]
struct LogRead {
    request: LogBackfillRequest,
    session_id: String,
    generation: u64,
}

#[derive(Default)]
struct WireTools {
    log_error: Option<TrailError>,
    log_reads: Mutex<Vec<LogRead>>,
    clipboard: Mutex<String>,
}

fn entry(raw: &str, message: &str) -> LogEntry {
    let mut entry = LogEntry::new(raw, LogSeverity::Info, message);
    entry.source_timestamp = Some("2026-08-02T00:00:00Z".to_owned());
    entry.source_level = Some("info".to_owned());
    entry.tag = Some("Trail".to_owned());
    entry.process = Some("Trail Runner".to_owned());
    entry.process_id = Some(123);
    entry.thread_id = Some(456);
    entry
}

impl Capabilities for WireTools {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        request.offer::<dyn LogsToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn AppDataToolProvider<ToolSessionContext>>(|| self.clone());
        request.offer::<dyn ClipboardToolProvider>(|| self.clone());
    }
}

#[async_trait]
impl ToolProvider for WireTools {
    fn provider_id(&self) -> &str {
        "wire-ios-tools"
    }

    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosSimulator
    }

    async fn capabilities(&self, _context: &ToolSessionContext) -> TrailResult<Vec<ToolCapabilityAvailability>> {
        let ready = |id: &str| ToolOperationAvailability::new(id, ToolCapabilityStatus::Ready, None);
        Ok(vec![
            ToolCapabilityAvailability::new(
                ToolCapabilityId::AppData,
                ToolCapabilityStatus::Ready,
                vec![ready("listSources"), ready("readContent"), ready("readTable")],
                None,
            ),
            ToolCapabilityAvailability::new(
                ToolCapabilityId::Logs,
                ToolCapabilityStatus::Degraded,
                vec![
                    ToolOperationAvailability::new(
                        "follow",
                        ToolCapabilityStatus::Unavailable,
                        Some(SafeDiagnostic::new(
                            "follow_unavailable",
                            "Live log streaming is unavailable in this fixture.",
                            Vec::new(),
                        )),
                    ),
                    ready("backfill"),
                ],
                Some(SafeDiagnostic::new(
                    "logs_degraded",
                    "Only log backfill is available in this fixture.",
                    Vec::new(),
                )),
            ),
        ])
    }
}

#[async_trait]
impl LogsToolProvider<ToolSessionContext> for WireTools {
    fn provider_id(&self) -> &str {
        ToolProvider::provider_id(self)
    }

    async fn read_log_backfill(
        &self,
        request: &LogBackfillRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<LogBackfillProviderPayload> {
        self.log_reads.lock().unwrap().push(LogRead {
            request: request.clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
        });
        match &self.log_error {
            Some(error) => Err(error.clone()),
            None => Ok(LogBackfillProviderPayload {
                entries: vec![entry("recent", "recent log"), entry("older", "older log")],
                ..LogBackfillProviderPayload::default()
            }),
        }
    }
}

#[async_trait]
impl AppDataToolProvider<ToolSessionContext> for WireTools {
    async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<AppDataSourceListPayload> {
        Ok(AppDataSourceListPayload {
            sources: vec![AppDataSource {
                kind: AppDataSourceKind::UserDefaults,
                name: "UserDefaults".to_owned(),
                source_id: format!("Library/Preferences/{}.plist", request.application_id),
            }],
            note: None,
            truncated: false,
        })
    }

    async fn read_app_data_content(
        &self,
        _request: &AppDataReadContentRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<AppDataContent> {
        let entry = AppDataEntry {
            key: "greeting".to_owned(),
            value: "hello".to_owned(),
            value_type: Some("string".to_owned()),
            truncated: false,
        };
        Ok(AppDataContent::KeyValue {
            groups: vec![AppDataGroup { name: "app".to_owned(), entries: vec![entry], truncated: false }],
            note: None,
            truncated: false,
        })
    }

    async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        _context: &ToolSessionContext,
    ) -> TrailResult<AppDataTablePage> {
        Ok(AppDataTablePage {
            columns: Vec::new(),
            rows: Vec::new(),
            total_rows: 0,
            total_rows_is_lower_bound: false,
            offset: request.offset,
            truncated: false,
            note: None,
        })
    }
}

#[async_trait]
impl ClipboardToolProvider for WireTools {
    async fn read_clipboard(&self, _context: &ToolSessionContext) -> TrailResult<String> {
        Ok(self.clipboard.lock().unwrap().clone())
    }

    async fn write_clipboard(&self, text: &str, _context: &ToolSessionContext) -> TrailResult<()> {
        text.clone_into(&mut self.clipboard.lock().unwrap());
        Ok(())
    }
}

#[tokio::test]
async fn an_automatic_selector_answers_the_tools_of_the_device_it_found() {
    let daemon = Daemon::with_tools(Arc::new(WireTools::default()));
    let request = json!({ "deviceId": "@started", "clientKind": "test", "clientInstanceId": "selector-tools" });
    let tools = daemon.json("listToolCapabilities", &request).await;
    assert_eq!(tools["deviceId"], DEVICE);
    let capabilities = tools["capabilities"].as_array().unwrap();
    let ids: Vec<_> = capabilities.iter().map(|capability| capability["capabilityId"].as_str().unwrap()).collect();
    assert_eq!(ids, ["appData", "logs"]);
    assert_eq!(capabilities[1]["status"], "degraded");
    assert_eq!(capabilities[1]["diagnostic"]["code"], "logs_degraded");
    daemon.assert_idle();
}

#[tokio::test]
async fn a_log_backfill_forwards_the_request_and_names_its_session() {
    let tools = Arc::new(WireTools::default());
    let daemon = Daemon::with_tools(tools.clone());
    let body = json!({ "scope": "application", "applicationId": APPLICATION, "limit": 2, "lookbackSeconds": 17 });
    let answer = daemon.json("readLogBackfill", &client(body)).await;
    assert_eq!(answer["deviceId"], DEVICE);
    assert_eq!(answer["scope"], "application");
    assert_eq!(answer["applicationId"], APPLICATION);
    assert_eq!(answer["limit"], 2);
    assert_eq!(answer["lookbackSeconds"], 17);
    let raw: Vec<_> = answer["entries"].as_array().unwrap().iter().map(|entry| entry["raw"].clone()).collect();
    assert_eq!(raw, ["recent", "older"]);
    assert_eq!(answer["metadata"]["correlationId"], CORRELATION);

    let reads = tools.log_reads.lock().unwrap().clone();
    let request =
        LogBackfillRequest::new(LogBackfillScope::Application, Some(APPLICATION.to_owned()), 2, 17, None).unwrap();
    assert_eq!(
        reads,
        [LogRead {
            request,
            session_id: answer["sessionId"].as_str().unwrap().to_owned(),
            generation: answer["generation"].as_u64().unwrap(),
        }]
    );
    daemon.assert_idle();
}

#[tokio::test]
async fn logs_of_an_app_that_is_not_running_keep_the_error_and_no_lease() {
    let error = TrailError::new(TrailErrorCode::ApplicationNotRunning, "The requested application is not running.")
        .retryable(true)
        .detail("applicationId", APPLICATION)
        .cause(TrailErrorCode::ApplicationNotRunning);
    let daemon = Daemon::with_tools(Arc::new(WireTools { log_error: Some(error.clone()), ..WireTools::default() }));
    let body = json!({ "scope": "application", "applicationId": APPLICATION, "limit": 1, "lookbackSeconds": 5 });
    assert_eq!(daemon.refusal("readLogBackfill", &client(body)).await, error);
    daemon.assert_idle();
}

#[tokio::test]
async fn app_data_is_listed_read_and_paged_for_one_application() {
    let daemon = Daemon::with_tools(Arc::new(WireTools::default()));
    let source = "Library/Preferences/com.example.app.plist";
    let sources = daemon.json("listAppDataSources", &client(json!({ "applicationId": APPLICATION }))).await;
    assert_eq!(sources["deviceId"], DEVICE);
    assert_eq!(sources["applicationId"], APPLICATION);
    assert_eq!(sources["sources"].as_array().unwrap().len(), 1);
    assert_eq!(sources["sources"][0]["sourceId"], source);

    let content =
        daemon.json("readAppDataContent", &client(json!({ "applicationId": APPLICATION, "sourceId": source }))).await;
    assert_eq!(content["sourceId"], source);
    assert_eq!(content["groups"][0]["entries"][0]["key"], "greeting");

    let page = json!({
        "applicationId": APPLICATION, "sourceId": source, "table": "notes",
        "offset": 20, "limit": 10, "includeInternal": false,
    });
    let page = daemon.json("readAppDataTable", &client(page)).await;
    assert_eq!(page["table"], "notes");
    assert_eq!(page["offset"], 20);
    daemon.assert_idle();
}

#[tokio::test]
async fn text_too_long_for_the_clipboard_never_reaches_the_device() {
    let daemon = Daemon::with_tools(Arc::new(WireTools::default()));
    let long = "a".repeat(ClipboardContract::MAXIMUM_UTF8_BYTES + 1);
    let refused = daemon.refusal("writeClipboard", &client(json!({ "text": long }))).await;
    assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
    assert_eq!(daemon.application.session_snapshots().unwrap(), []);

    daemon.json("writeClipboard", &client(json!({ "text": "olá" }))).await;
    let read = daemon.json("readClipboard", &client(json!({}))).await;
    assert_eq!(read["text"], "olá");
    daemon.assert_idle();
}

#[tokio::test]
async fn a_tool_the_provider_lacks_is_an_unavailable_capability() {
    let daemon = Daemon::with_tools(Arc::new(WireTools::default()));
    for operation in ["readRegionalSettings", "getBiometricEnrollment", "describeCamera"] {
        let refused = daemon.refusal(operation, &client(json!({}))).await;
        assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable, "{operation}");
    }
    daemon.assert_idle();
}

#[tokio::test]
async fn a_screen_reader_request_does_one_thing() {
    let daemon = Daemon::with_tools(Arc::new(WireTools::default()));
    let both = json!({ "command": "next", "moveTo": { "elementId": "node-1" } });
    for body in [json!({}), both] {
        let refused = daemon.refusal("screenReaderCommand", &client(body)).await;
        assert_eq!(refused.message, "Send exactly one of `command` or `moveTo`.");
        assert_eq!(refused.detail_value("field"), Some("command"));
    }
    for (body, field) in [
        (json!({ "enabled": true, "speechRate": 0.5 }), "speechRate"),
        (json!({ "speechRate": 0.5, "captionPanel": true }), "captionPanel"),
    ] {
        let refused = daemon.refusal("screenReaderState", &client(body)).await;
        assert_eq!(refused.code, TrailErrorCode::InvalidArgument);
        assert_eq!(refused.detail_value("field"), Some(field));
    }
    assert_eq!(daemon.application.session_snapshots().unwrap(), []);
}
