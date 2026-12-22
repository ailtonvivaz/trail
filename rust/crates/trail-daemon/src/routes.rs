//! REST routes and the WebSocket upgrades.

use crate::error::{ApiError, ApiResult, correlation_id};
use crate::observations;
use crate::state::AppState;
use axum::Json;
use axum::Router;
use axum::extract::ws::WebSocketUpgrade;
use axum::extract::State;
use axum::http::{HeaderValue, StatusCode, header};
use axum::response::{IntoResponse, Response};
use axum::routing::{any, get, post};
use trail_api::*;

pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/v0/health", get(health))
        .route("/v0/devices", get(devices))
        .route("/v0/device-starts", post(device_start))
        .route("/v0/device-stops", post(device_stop))
        .route("/v0/sessions", get(sessions))
        .route("/v0/perception-snapshots", post(perception))
        .route("/v0/input-actions", post(input_action))
        .route("/v0/screen-images", post(screen_image))
        .route("/v0/screen-info", post(screen_info))
        .route("/v0/daemon/shutdown", post(shutdown))
        .route("/v0/observations", any(observations_upgrade))
        .fallback(not_ported)
        .layer(axum::middleware::from_fn_with_state(state.clone(), crate::guard::admit))
        .with_state(state)
}

pub fn metadata() -> ResponseMetadata {
    ResponseMetadata {
        protocol_version: ProtocolVersion::CURRENT,
        correlation_id: correlation_id(),
    }
}

fn draining() -> ApiError {
    ApiError(TrailError::new(ErrorCode::DaemonUnavailable, "The daemon is draining or stopped.").retryable(true))
}

/// Parses a JSON body into the contract type, with the error the Swift daemon gives a request
/// that does not match the protocol.
fn decode<T: serde::de::DeserializeOwned>(body: &[u8]) -> ApiResult<T> {
    serde_json::from_slice(body).map_err(|error| {
        tracing::debug!(%error, "request body does not match the contract");
        ApiError::new(ErrorCode::InvalidArgument, "The request did not match the Trail protocol.")
    })
}

async fn health(State(state): State<AppState>) -> ApiResult<Json<HealthResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let mut adapters = Vec::new();
    for adapter in state.adapters() {
        adapters.push(adapter.health().await);
    }
    adapters.sort_by(|a, b| a.adapter_id.cmp(&b.adapter_id));
    Ok(Json(HealthResponse {
        status: "ready".into(),
        daemon_boot_id: state.boot_id().to_string(),
        adapters,
        metadata: metadata(),
    }))
}

/// The full inventory, as `GET /v0/devices` and the `devices` topic serve it.
pub async fn device_list(state: &AppState) -> DeviceListResponse {
    let mut devices = Vec::new();
    let mut diagnostics = Vec::new();
    let mut not_configured = Vec::new();
    for adapter in state.adapters() {
        let listing = adapter.devices().await;
        devices.extend(listing.devices);
        diagnostics.extend(listing.diagnostics);
        if let Some(reason) = listing.not_configured {
            not_configured.push(HostPlatformSetup {
                adapter_id: adapter.adapter_id().to_string(),
                platform: adapter.platform(),
                reason,
            });
        }
    }
    devices.sort_by(|a, b| a.device_id.cmp(&b.device_id));
    crate::selection::assign_references(&mut devices);
    let configuration_required = (!not_configured.is_empty() && devices.is_empty()).then_some(true);
    DeviceListResponse {
        devices,
        diagnostics,
        not_configured: (!not_configured.is_empty()).then_some(not_configured),
        configuration_required,
        metadata: metadata(),
    }
}

async fn devices(State(state): State<AppState>) -> ApiResult<Json<DeviceListResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let list = device_list(&state).await;
    state.observations().publish("devices", None, &ObservedDevices(&list));
    Ok(Json(list))
}

/// The `devices` topic value without the per-response correlation id, so an unchanged inventory
/// has unchanged bytes and is not re-sent.
pub struct ObservedDevices<'a>(pub &'a DeviceListResponse);

impl serde::Serialize for ObservedDevices<'_> {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut value = serde_json::to_value(self.0).map_err(serde::ser::Error::custom)?;
        if let Some(metadata) = value.get_mut("metadata").and_then(|m| m.as_object_mut()) {
            metadata.insert("correlationId".into(), serde_json::Value::String("corr-observation".into()));
        }
        // Observation time changes on every read; it is not part of what changed.
        if let Some(devices) = value.get_mut("devices").and_then(|d| d.as_array_mut()) {
            for device in devices {
                if let Some(object) = device.as_object_mut() {
                    object.insert("observedMonotonicNanoseconds".into(), 0.into());
                }
            }
        }
        value.serialize(serializer)
    }
}

async fn device_start(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Json<DeviceStartResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let request: DeviceStartRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, false).await?;
    let adapter = state.adapter_for(&device_id).ok_or_else(|| crate::selection::not_found(&request.device_id))?;
    let before = find_device(&state, &device_id).await;
    let already_started = before.as_ref().is_some_and(|d| d.observed_state == DeviceObservedState::Started);
    if !already_started {
        adapter.start(&device_id, request.cold_boot.unwrap_or(false)).await?;
    }
    let device = find_device(&state, &device_id).await.ok_or_else(|| crate::selection::not_found(&device_id))?;
    publish_devices(&state).await;
    Ok(Json(DeviceStartResponse { device, already_started, metadata: metadata() }))
}

async fn device_stop(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Response> {
    if !state.accepting() {
        return Err(draining());
    }
    let request: DeviceStopRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, false).await?;
    let adapter = state.adapter_for(&device_id).ok_or_else(|| crate::selection::not_found(&request.device_id))?;
    let before = find_device(&state, &device_id).await;
    let already_stopped = before.as_ref().is_some_and(|d| d.observed_state == DeviceObservedState::Stopped);
    state.sessions().retire(&device_id).await;
    if !already_stopped {
        adapter.stop(&device_id).await?;
    }
    let device = find_device(&state, &device_id).await.ok_or_else(|| crate::selection::not_found(&device_id))?;
    publish_devices(&state).await;
    Ok(Json(DeviceStopResponse { device, already_stopped, metadata: metadata() }).into_response())
}

pub async fn find_device(state: &AppState, device_id: &str) -> Option<DeviceDescriptor> {
    device_list(state).await.devices.into_iter().find(|d| d.device_id == device_id)
}

pub async fn publish_devices(state: &AppState) {
    let list = device_list(state).await;
    state.observations().publish("devices", None, &ObservedDevices(&list));
}

async fn sessions(State(state): State<AppState>) -> ApiResult<Json<SessionListResponse>> {
    Ok(Json(SessionListResponse { sessions: crate::selection::session_snapshots(&state), metadata: metadata() }))
}

async fn perception(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Json<PerceptionSnapshotResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let mut request: PerceptionSnapshotRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, true).await?;
    request.device_id = device_id.clone();
    let mut response = state.sessions().run(&state, &device_id, |s| async move { s.perception(&request).await }).await?;
    response.metadata = metadata();
    Ok(Json(response))
}

async fn input_action(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Json<InputActionResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let mut request: InputActionRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, true).await?;
    request.device_id = device_id.clone();
    let mut response = state.sessions().run(&state, &device_id, |s| async move { s.perform(&request).await }).await?;
    response.metadata = metadata();
    Ok(Json(response))
}

async fn screen_image(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Response> {
    if !state.accepting() {
        return Err(draining());
    }
    let request: OutputRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, true).await?;
    let png = state.sessions().run(&state, &device_id, |s| async move { s.screenshot_png().await }).await?;
    let mut response = (StatusCode::OK, png).into_response();
    response.headers_mut().insert(header::CONTENT_TYPE, HeaderValue::from_static("image/png"));
    Ok(response)
}

async fn screen_info(State(state): State<AppState>, body: axum::body::Bytes) -> ApiResult<Json<ScreenInfoResponse>> {
    if !state.accepting() {
        return Err(draining());
    }
    let request: OutputRequest = decode(&body)?;
    let device_id = crate::selection::resolve(&state, &request.device_id, true).await?;
    let mut response = state.sessions().run(&state, &device_id, |s| async move { s.screen_info().await }).await?;
    response.metadata = metadata();
    Ok(Json(response))
}

async fn shutdown(State(state): State<AppState>) -> Response {
    let body = ShutdownResponse { accepted: true, daemon_boot_id: state.boot_id().to_string(), metadata: metadata() };
    // The response is written before the listener drains: graceful shutdown finishes in-flight
    // requests, so the client always reads its 202.
    state.begin_shutdown();
    (StatusCode::ACCEPTED, Json(body)).into_response()
}

async fn observations_upgrade(State(state): State<AppState>, upgrade: WebSocketUpgrade) -> Response {
    upgrade
        .max_message_size(observations::MAXIMUM_CLIENT_MESSAGE_BYTES)
        .max_frame_size(observations::MAXIMUM_CLIENT_MESSAGE_BYTES)
        .on_upgrade(move |socket| observations::serve(socket, state))
}

async fn not_ported(uri: axum::http::Uri) -> ApiError {
    ApiError::not_ported(uri.path())
}
