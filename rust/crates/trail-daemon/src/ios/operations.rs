//! Who serves each REST operation: this process, the iOS provider, or both.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::future::BoxFuture;
use percent_encoding::{AsciiSet, NON_ALPHANUMERIC, utf8_percent_encode};
use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use trail_api as api;
use trail_base::{DeviceId, TrailErrorCode, TrailResult};
use trail_client::wire::{DaemonSocket, ForwardedAnswer, ForwardedRequest};
use trail_daemon_application::DaemonApplication;
use trail_daemon_operations::{OperationBody, OperationFailure, OperationReply, OperationRequest, OperationResult};
use trail_daemon_services::DeviceCatalog;
use trail_device::DeviceSelectionScope;
use trail_ios::{IosInventory, IosProviderCall, is_ios};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::SessionCallConfirmation;

use crate::transport::{CONTRACT_OPERATIONS, ContractOperation, DaemonOperations, ForeignChannels, not_served_error};

static LOG: Logger = Logger::new(Area::Daemon, "ios-provider");

/// Health answers at once, whatever the provider is doing.
const HEALTH_BUDGET: Duration = Duration::from_millis(250);

const PATH_COMPONENT: &AsciiSet = &NON_ALPHANUMERIC.remove(b'-').remove(b'.').remove(b'_').remove(b'~');

/// The headers a reply carries beside its body, by the names of the contract. The rest of the
/// provider's headers are about its own connection.
const RELAYED_HEADERS: &[&str] = &[
    "X-Trail-Application-ID",
    "X-Trail-Icon-Revision",
    "X-Trail-Asset-SHA256",
    "X-Trail-Asset-Content-Type",
    "X-Trail-Asset-Byte-Count",
    "X-Trail-Traffic-ID",
    "X-Trail-Body-SHA256",
    "X-Trail-Body-Byte-Count",
    "X-Trail-Correlation-ID",
    "X-Trail-Device-ID",
    "X-Trail-Session-ID",
    "X-Trail-Session-Generation",
    "X-Trail-Camera-Preview-Origin",
    "X-Trail-Pixel-Width",
    "X-Trail-Pixel-Height",
    "X-Trail-Safe-Area-X",
    "X-Trail-Safe-Area-Y",
    "X-Trail-Safe-Area-Width",
    "X-Trail-Safe-Area-Height",
    "X-Trail-Captured-At-Nanoseconds",
    "X-Trail-Viewport-X",
    "X-Trail-Viewport-Y",
    "X-Trail-Viewport-Width",
    "X-Trail-Viewport-Height",
    "X-Trail-Screen-Scale",
    "X-Trail-Screen-Orientation",
    "X-Trail-Device-Physical-Orientation",
    "X-Trail-Content-SHA256",
    "X-Trail-Frame-Revision",
    "Cache-Control",
    "Content-Range",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Selection {
    /// It must be started.
    Started,
    /// Listed, in any state.
    Discovered,
    /// Listed or remembered.
    Known,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Route {
    /// The device its body names decides; without one, this process.
    Device(Selection),
    /// Both answer and the two become one.
    Devices,
    Sessions,
    Health,
    HostReadiness,
    /// It names something one of the two made: this process, then a provider that is up.
    Made,
    Crashes,
    CrashDeletion,
    CaptureDeletion,
    /// It holds for the devices of both: this process keeps it and the provider hears of it.
    Settings,
    /// The Mac's own frameworks do it where this process cannot.
    AppleFallback,
    /// It exists for iOS devices alone.
    Provider,
}

fn route(operation_id: &str) -> Route {
    match operation_id {
        "listDevices" => Route::Devices,
        "listSessions" => Route::Sessions,
        "getHealth" => Route::Health,
        "getHostReadiness" => Route::HostReadiness,
        "readActionBatch" | "cancelActionBatch" | "readScenarioRun" | "cancelScenarioRun" | "stopCapture"
        | "readCrash" | "exportCrash" | "readNetworkBody" | "exportNetworkHAR" => Route::Made,
        "listCrashes" => Route::Crashes,
        "deleteCrashes" => Route::CrashDeletion,
        "deleteCaptures" => Route::CaptureDeletion,
        "setPhysicalDevicePreferences" | "changeCaptureSettings" => Route::Settings,
        "exportCapture" | "searchLocationPlaces" => Route::AppleFallback,
        "getSimulatorProfile"
        | "getSimulatorProfileCatalog"
        | "changeSimulatorProfile"
        | "measureSimulatorProfile"
        | "getMicrophoneDriver"
        | "changeMicrophoneDriver" => Route::Provider,
        "forgetDevice" | "releaseDevice" => Route::Device(Selection::Known),
        "startDevice"
        | "stopDevice"
        | "restartDevice"
        | "deleteDevice"
        | "takeOverDevice"
        | "useDevice"
        | "useDeviceOverWifi"
        | "disconnectPhysicalDevice"
        | "presentDevice"
        | "resolveDeviceFrame"
        | "repairDeviceFrame"
        | "readDeviceFrameAsset"
        | "diagnoseDeviceFrame"
        | "readDeviceModelAsset"
        | "getDeviceDrivers" => Route::Device(Selection::Discovered),
        _ => Route::Device(Selection::Started),
    }
}

/// The operations of this daemon with an iOS provider beside it.
#[derive(Clone)]
pub struct IosOperations {
    own: Arc<dyn DaemonOperations>,
    application: Arc<DaemonApplication>,
    inventory: Arc<IosInventory>,
}

impl DaemonOperations for IosOperations {
    fn serve(&self, operation_id: &str, request: OperationRequest) -> Option<BoxFuture<'static, OperationResult>> {
        let operation = CONTRACT_OPERATIONS.iter().find(|operation| operation.operation_id == operation_id)?;
        let bridge = self.clone();
        Some(Box::pin(async move { bridge.answer(operation, request).await }))
    }

    fn foreign_channels(&self) -> Option<Arc<dyn ForeignChannels>> {
        Some(Arc::new(self.clone()))
    }
}

#[async_trait]
impl ForeignChannels for IosOperations {
    async fn device(&self, selector: &str) -> Option<String> {
        let device = match DeviceId::parse(selector) {
            Ok(device) => device,
            // The channel's own handler says why nothing was chosen.
            Err(_) => self.select(selector, Selection::Started).await.ok()?,
        };
        is_ios(device.as_str()).then(|| device.as_str().to_owned())
    }

    async fn open(&self, path: &str, client_name: Option<&str>) -> TrailResult<DaemonSocket> {
        let call = IosProviderCall { client_name: client_name.map(str::to_owned), confirmed: false };
        self.inventory.provider().connect(path, &call).await
    }
}

impl IosOperations {
    pub fn new(
        own: Arc<dyn DaemonOperations>,
        application: Arc<DaemonApplication>,
        inventory: Arc<IosInventory>,
    ) -> Self {
        Self { own, application, inventory }
    }

    async fn answer(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        match route(operation.operation_id) {
            Route::Device(selection) => self.on_device(operation, request, selection).await,
            Route::Devices => self.devices(operation, request).await,
            Route::Sessions => self.sessions(operation, request).await,
            Route::Health => self.health(operation, request).await,
            Route::HostReadiness => self.host_readiness(operation, request).await,
            Route::Made => self.made(operation, request).await,
            Route::Crashes => self.crashes(operation, request).await,
            Route::CrashDeletion => self.crash_deletion(operation, request).await,
            Route::CaptureDeletion => self.capture_deletion(operation, request).await,
            Route::Settings => self.settings(operation, request).await,
            Route::AppleFallback => match self.own(operation, request.clone()).await {
                Err(OperationFailure::Trail(error)) if error.code == TrailErrorCode::CapabilityUnavailable => {
                    self.forward(operation, &request).await
                }
                answered => answered,
            },
            Route::Provider => self.forward(operation, &request).await,
        }
    }

    async fn own(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        match self.own.serve(operation.operation_id, request) {
            Some(work) => work.await,
            None => Err(not_served_error(operation.operation_id).into()),
        }
    }

    async fn on_device(
        &self,
        operation: &'static ContractOperation,
        mut request: OperationRequest,
        selection: Selection,
    ) -> OperationResult {
        // A body that names no device, or does not read, is this process's to answer.
        let body: Option<Value> = serde_json::from_slice(&request.body).ok();
        let Some(selector) = body.as_ref().and_then(|body| body.get("deviceId")?.as_str()) else {
            return self.own(operation, request).await;
        };
        let device_id = match DeviceId::parse(selector) {
            Ok(device_id) => device_id,
            Err(_) => self.select(selector, selection).await?,
        };
        if !trail_ios::is_ios(device_id.as_str()) {
            return self.own(operation, request).await;
        }
        if selector != device_id.as_str()
            && let Some(mut body) = body
        {
            body["deviceId"] = Value::from(device_id.as_str());
            request.body = encoded(&body)?;
        }
        self.forward(operation, &request).await
    }

    async fn select(&self, selector: &str, selection: Selection) -> TrailResult<DeviceId> {
        let application = &self.application;
        match selection {
            Selection::Started => application.resolve_device_selector(selector, DeviceSelectionScope::Started).await,
            Selection::Discovered => {
                application.resolve_device_selector(selector, DeviceSelectionScope::Discovered).await
            }
            Selection::Known => application.resolve_known_device_selector(selector).await,
        }
    }

    /// What `operation` made may be on either side. The answer of this process stands when the
    /// provider does not know it either.
    async fn made(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let own = self.own(operation, request.clone()).await;
        if own.is_ok() || !self.inventory.provider().is_running() {
            return own;
        }
        match self.forward(operation, &request).await {
            Ok(reply) if reply.status < 300 => Ok(reply),
            Ok(reply) => {
                LOG.debug(
                    "The iOS provider did not answer for it either",
                    &[
                        ("operation", LogValue::public(operation.operation_id)),
                        ("status", LogValue::public(reply.status)),
                    ],
                );
                own
            }
            Err(OperationFailure::Trail(error)) => {
                LOG.debug("The iOS provider could not be asked", &[("error", LogValue::error(&error))]);
                own
            }
            Err(_) => own,
        }
    }

    /// The crashes of one device are of whoever drives it; the whole collection is out of both.
    async fn crashes(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let Ok(asked) = serde_json::from_slice::<api::CrashListRequest>(&request.body) else {
            return self.own(operation, request).await;
        };
        if let Some(selector) = &asked.device_id {
            return match self.ios_device(selector).await? {
                Some(device_id) => {
                    let asked = api::CrashListRequest { device_id: Some(device_id), ..asked };
                    self.forward(operation, &with_body(&request, &asked)?).await
                }
                None => self.own(operation, request).await,
            };
        }
        let (own, ios) = tokio::join!(self.own(operation, request.clone()), self.asked(operation, &request));
        let own = own?;
        let Some(ios) = ios else { return Ok(own) };
        let (own, reply) = read(own)?;
        written(&trail_ios::crash_list(own, ios, asked.limit), reply)
    }

    async fn crash_deletion(
        &self,
        operation: &'static ContractOperation,
        request: OperationRequest,
    ) -> OperationResult {
        match serde_json::from_slice::<api::CrashDeleteRequest>(&request.body) {
            Ok(api::CrashDeleteRequest { crash_ids: Some(crash_ids), filter: None }) => {
                let mut ios = Vec::new();
                let mut own = Vec::new();
                for crash_id in crash_ids {
                    let part = if self.knows("readCrash", json!({ "crashId": crash_id }), &request).await {
                        &mut own
                    } else {
                        &mut ios
                    };
                    part.push(crash_id);
                }
                // An id nobody knows refuses the whole deletion, so the provider answers for its
                // part before anything is deleted here.
                if ios.is_empty() || !self.inventory.provider().is_running() {
                    return self.own(operation, request).await;
                }
                let part = |crash_ids| api::CrashDeleteRequest { crash_ids: Some(crash_ids), filter: None };
                let forwarded = self.forward(operation, &with_body(&request, &part(ios))?).await?;
                if own.is_empty() || forwarded.status != 200 {
                    return Ok(forwarded);
                }
                let own = self.own(operation, with_body(&request, &part(own))?).await?;
                with_deleted(own, forwarded)
            }
            Ok(api::CrashDeleteRequest { crash_ids: None, filter: Some(filter) }) => {
                if let Some(selector) = &filter.device_id {
                    let Some(device_id) = self.ios_device(selector).await? else {
                        return self.own(operation, request).await;
                    };
                    let filter = api::CrashFilter { device_id: Some(device_id), ..filter };
                    let asked = api::CrashDeleteRequest { crash_ids: None, filter: Some(filter) };
                    return self.forward(operation, &with_body(&request, &asked)?).await;
                }
                let own = self.own(operation, request.clone()).await?;
                let ios: Option<api::CrashDeleteResponse> = self.asked(operation, &request).await;
                let Some(ios) = ios else { return Ok(own) };
                let (mut own, reply): (api::CrashDeleteResponse, _) = read(own)?;
                own.deleted.extend(ios.deleted);
                written(&own, reply)
            }
            _ => self.own(operation, request).await,
        }
    }

    /// The gallery is one, but a video still recording is stopped only by the process that records
    /// it: each deletes the Captures of its own devices.
    async fn capture_deletion(
        &self,
        operation: &'static ContractOperation,
        request: OperationRequest,
    ) -> OperationResult {
        let asked = serde_json::from_slice::<api::CaptureDeleteRequest>(&request.body);
        let (Ok(asked), true) = (asked, self.inventory.provider().is_running()) else {
            return self.own(operation, request).await;
        };
        let mut ios = Vec::new();
        let mut own = Vec::new();
        for capture_id in asked.capture_ids {
            let part = if self.is_capture_of_ios(&capture_id, &request).await { &mut ios } else { &mut own };
            part.push(capture_id);
        }
        if ios.is_empty() {
            return self.own(operation, request).await;
        }
        let part = |capture_ids| api::CaptureDeleteRequest { capture_ids };
        let forwarded = self.forward(operation, &with_body(&request, &part(ios))?).await?;
        if own.is_empty() || forwarded.status != 200 {
            return Ok(forwarded);
        }
        with_deleted(self.own(operation, with_body(&request, &part(own))?).await?, forwarded)
    }

    async fn is_capture_of_ios(&self, capture_id: &str, request: &OperationRequest) -> bool {
        let Some(reply) = self.read_own("readCapture", json!({ "captureId": capture_id }), request).await else {
            return false;
        };
        let Ok((answer, _)) = read::<api::CaptureResponse>(reply) else { return false };
        answer.capture.device_id.is_some_and(|device_id| is_ios(&device_id))
    }

    /// Whether `operation_id` answers for `body` in this process.
    async fn knows(&self, operation_id: &'static str, body: Value, request: &OperationRequest) -> bool {
        self.read_own(operation_id, body, request).await.is_some()
    }

    async fn read_own(
        &self,
        operation_id: &'static str,
        body: Value,
        request: &OperationRequest,
    ) -> Option<OperationReply> {
        let work = self.own.serve(operation_id, with_body(request, &body).ok()?)?;
        // Not known here is an answer, not a failure.
        work.await.ok()
    }

    /// The change is made here; a provider that did not hear of it reads it when it next starts.
    async fn settings(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let own = self.own(operation, request.clone()).await?;
        if self.inventory.provider().is_running() {
            // Whatever went wrong is logged, and the answer is this process's either way.
            let _: Option<Value> = self.asked(operation, &request).await;
        }
        Ok(own)
    }

    /// The canonical id when `selector` names an iOS device, listed or not: what it left behind
    /// outlives it.
    async fn ios_device(&self, selector: &str) -> TrailResult<Option<String>> {
        let named = DeviceCatalog::session_default(selector)?.unwrap_or(selector);
        let device_id = match DeviceId::parse(named) {
            Ok(device_id) => device_id,
            Err(_) => match self.select(selector, Selection::Started).await {
                Err(error) if matches!(error.code, TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceNotReady) => {
                    self.select(selector, Selection::Discovered).await?
                }
                selected => selected?,
            },
        };
        Ok(is_ios(device_id.as_str()).then(|| device_id.as_str().to_owned()))
    }

    async fn devices(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let call = provider_call(&request);
        let (own, ios) = tokio::join!(self.own(operation, request), self.inventory.refresh(&call));
        let (own, reply) = read(own?)?;
        if let Err(error) = &ios {
            LOG.warning("The iOS devices could not be listed", &[("error", LogValue::error(error))]);
        }
        written(&trail_ios::merged_devices(own, ios.map(|list| (*list).clone()))?, reply)
    }

    async fn sessions(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let (own, ios) = tokio::join!(self.own(operation, request.clone()), async {
            // Without a provider there is no iOS Session.
            if !self.inventory.provider().is_running() {
                return None;
            }
            self.asked(operation, &request).await
        });
        let own = own?;
        let Some(ios) = ios else { return Ok(own) };
        let (own, reply) = read(own)?;
        written(&trail_ios::session_list(own, ios), reply)
    }

    async fn health(&self, operation: &'static ContractOperation, request: OperationRequest) -> OperationResult {
        let (own, ios) = tokio::join!(self.own(operation, request.clone()), async {
            if !self.inventory.provider().is_running() {
                return None;
            }
            tokio::time::timeout(HEALTH_BUDGET, self.asked(operation, &request)).await.ok().flatten()
        });
        let own = own?;
        let Some(ios) = ios else { return Ok(own) };
        let (own, reply) = read(own)?;
        written(&trail_ios::health(own, ios), reply)
    }

    async fn host_readiness(
        &self,
        operation: &'static ContractOperation,
        request: OperationRequest,
    ) -> OperationResult {
        let (own, ios) = tokio::join!(self.own(operation, request.clone()), self.asked(operation, &request));
        let own = own?;
        let Some(ios) = ios else { return Ok(own) };
        let (own, reply) = read(own)?;
        written(&trail_ios::host_readiness(own, ios), reply)
    }

    /// The provider's part of a merged answer; `None`, logged, when it has none to give.
    async fn asked<T: DeserializeOwned>(
        &self,
        operation: &'static ContractOperation,
        request: &OperationRequest,
    ) -> Option<T> {
        let asked = async {
            let reply = self.forward(operation, request).await?;
            let OperationBody::Bytes { data, .. } = &reply.body else { return Err(OperationFailure::ResponseMismatch) };
            if reply.status != 200 {
                return Err(OperationFailure::ResponseMismatch);
            }
            serde_json::from_slice(data).map_err(|_| OperationFailure::ResponseMismatch)
        };
        match asked.await {
            Ok(value) => Some(value),
            Err(failure) => {
                LOG.warning(
                    "The iOS provider had no answer",
                    &[
                        ("operation", LogValue::public(operation.operation_id)),
                        ("cause", LogValue::private(format!("{failure:?}"))),
                    ],
                );
                None
            }
        }
    }

    /// The provider's answer as it is, errors included.
    async fn forward(&self, operation: &'static ContractOperation, request: &OperationRequest) -> OperationResult {
        let forwarded = ForwardedRequest {
            operation: operation.operation_id,
            method: operation.method,
            path: filled(operation.path, request),
            query: operation
                .query
                .iter()
                .filter_map(|item| Some((item.name.to_owned(), request.query.get(item.name)?.clone())))
                .collect(),
            body: match operation.request_body {
                Some(_) if !request.body.is_empty() => Some(named_client(request)?.into()),
                _ => None,
            },
        };
        let answer = self.inventory.provider().forward(forwarded, &provider_call(request)).await?;
        Ok(reply(answer))
    }
}

fn with_body(request: &OperationRequest, body: &impl Serialize) -> Result<OperationRequest, OperationFailure> {
    let body = serde_json::to_vec(body).map_err(|_| OperationFailure::RequestMismatch)?;
    Ok(OperationRequest { body, ..request.clone() })
}

/// The deletion of this process with what the provider deleted.
fn with_deleted(own: OperationReply, provider: OperationReply) -> OperationResult {
    #[derive(serde::Deserialize)]
    struct Deleted {
        deleted: Vec<Value>,
    }
    let OperationBody::Bytes { data, .. } = &provider.body else { return Err(OperationFailure::ResponseMismatch) };
    let provider: Deleted = serde_json::from_slice(data).map_err(|_| OperationFailure::ResponseMismatch)?;
    let (mut own, reply): (Value, _) = read(own)?;
    let deleted = own.get_mut("deleted").and_then(Value::as_array_mut).ok_or(OperationFailure::ResponseMismatch)?;
    deleted.extend(provider.deleted);
    written(&own, reply)
}

fn provider_call(request: &OperationRequest) -> IosProviderCall {
    IosProviderCall { client_name: request.client_name.clone(), confirmed: SessionCallConfirmation::is_confirmed() }
}

/// The body, saying who the client is as this daemon knows it: the provider only sees loopback.
fn named_client(request: &OperationRequest) -> Result<Vec<u8>, OperationFailure> {
    if !request.through_remote {
        return Ok(request.body.clone());
    }
    let mut body: Value = serde_json::from_slice(&request.body).map_err(|_| OperationFailure::RequestMismatch)?;
    if let Some(kind) = body.get_mut("clientKind") {
        *kind = Value::from(api::ClientKind::Remote.as_str());
    }
    encoded(&body)
}

fn encoded(body: &Value) -> Result<Vec<u8>, OperationFailure> {
    serde_json::to_vec(body).map_err(|_| OperationFailure::RequestMismatch)
}

fn filled(path: &str, request: &OperationRequest) -> String {
    let segments = path.split('/').map(|segment| {
        match segment.strip_prefix('{').and_then(|rest| rest.strip_suffix('}')).and_then(|name| request.path.get(name))
        {
            Some(value) => utf8_percent_encode(value, PATH_COMPONENT).to_string(),
            None => segment.to_owned(),
        }
    });
    segments.collect::<Vec<_>>().join("/")
}

fn reply(answer: ForwardedAnswer) -> OperationReply {
    let headers = RELAYED_HEADERS.iter().filter_map(|name| Some((*name, answer.header(name)?.to_owned()))).collect();
    let content_type = answer.header("Content-Type").unwrap_or("application/octet-stream").to_owned();
    let body = if answer.body.is_empty() {
        OperationBody::Empty
    } else {
        OperationBody::Bytes { content_type, data: answer.body.to_vec() }
    };
    OperationReply { status: answer.status, headers, body }
}

/// The JSON of this process's answer, and the answer to put the merged one in.
fn read<T: DeserializeOwned>(mut reply: OperationReply) -> Result<(T, OperationReply), OperationFailure> {
    let OperationBody::Json(body) = std::mem::replace(&mut reply.body, OperationBody::Empty) else {
        return Err(OperationFailure::ResponseMismatch);
    };
    Ok((serde_json::from_value(body).map_err(|_| OperationFailure::ResponseMismatch)?, reply))
}

fn written(body: &impl Serialize, mut reply: OperationReply) -> OperationResult {
    reply.body = OperationBody::Json(serde_json::to_value(body).map_err(|_| OperationFailure::ResponseMismatch)?);
    Ok(reply)
}
