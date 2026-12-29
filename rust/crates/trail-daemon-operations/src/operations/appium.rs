//! The saved Appium servers and devices.

use trail_api as api;
use trail_appium::{
    AppiumCredentialsCheck, AppiumDevice, AppiumHost, AppiumServer, NewAppiumDevice, NewAppiumServer, Secret,
};
use trail_base::{DeviceEnvironment, TrailError, TrailErrorCode, TrailResult};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listAppiumServers" => servers,
    "addAppiumServer" => add_server,
    "removeAppiumServer" => remove_server,
    "checkAppiumServer" => check_server,
    "listAppiumDevices" => devices,
    "addAppiumDevice" => add_device,
    "removeAppiumDevice" => remove_device,
}

/// What registers a server takes its key, so only this computer reaches any of it.
fn host(call: &Call) -> TrailResult<&AppiumHost> {
    if call.through_remote() {
        return Err(TrailError::new(TrailErrorCode::Forbidden, "Appium servers require a local connection."));
    }
    call.application().require_admission()?;
    call.application()
        .runtime()
        .appium()
        .map(|host| host.as_ref())
        .ok_or_else(|| TrailError::new(TrailErrorCode::CapabilityUnavailable, "This daemon serves no Appium devices."))
}

fn servers_reply(call: &Call, servers: Vec<AppiumServer>) -> OperationResult {
    OperationReply::json(&api::AppiumServersResponse {
        servers: servers
            .into_iter()
            .map(|server| api::AppiumServer { name: server.name, url: server.url, username: server.username })
            .collect(),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn servers(call: Call) -> OperationResult {
    let servers = host(&call)?.registry().servers()?;
    servers_reply(&call, servers)
}

async fn add_server(call: Call) -> OperationResult {
    let request: api::AddAppiumServerRequest = call.body()?;
    let registry = host(&call)?.registry();
    registry.add_server(NewAppiumServer {
        name: request.name,
        url: request.url,
        username: request.username,
        access_key: request.access_key.map(Secret::new),
        allow_plain_http: request.allow_plain_http.unwrap_or(false),
    })?;
    servers_reply(&call, registry.servers()?)
}

async fn remove_server(call: Call) -> OperationResult {
    let request: api::AppiumServerRequest = call.body()?;
    let registry = host(&call)?.registry();
    registry.remove_server(&request.name)?;
    servers_reply(&call, registry.servers()?)
}

async fn check_server(call: Call) -> OperationResult {
    let request: api::AppiumServerRequest = call.body()?;
    let check = host(&call)?.registry().check_server(&request.name).await?;
    OperationReply::json(&api::AppiumServerCheckResponse {
        credentials: match check.credentials {
            AppiumCredentialsCheck::Accepted => api::AppiumCredentials::Accepted,
            AppiumCredentialsCheck::ProvedOnlyByASession => api::AppiumCredentials::ProvedOnlyByASession,
        },
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

fn device(host: &AppiumHost, device: AppiumDevice) -> api::AppiumDevice {
    let namespace = device.device_id.namespace();
    let session = host.status(&device.device_id).map(|status| api::AppiumSession {
        open_for_seconds: seconds(status.open_for.as_secs()),
        closes_in_seconds: status.closes_in.map(|left| seconds(left.as_secs())),
    });
    api::AppiumDevice {
        end_reason: host.end_reason(&device.device_id).map(str::to_owned),
        session,
        platform: trail_wire::device_platform_wire(namespace.platform()),
        environment: trail_wire::device_environment(namespace.environment()),
        device_id: device.device_id.to_string(),
        name: device.name,
        server: device.server,
        model: device.model,
        os_version: device.os_version,
        app: device.app,
        capabilities: Some(device.capabilities.into_iter().collect())
            .filter(|extra: &std::collections::BTreeMap<_, _>| !extra.is_empty()),
        idle_limit_seconds: seconds(device.idle_limit_seconds),
    }
}

fn environment(value: api::DeviceEnvironment) -> DeviceEnvironment {
    match value {
        api::DeviceEnvironment::Simulator => DeviceEnvironment::Simulator,
        api::DeviceEnvironment::Emulator => DeviceEnvironment::Emulator,
        api::DeviceEnvironment::Physical => DeviceEnvironment::Physical,
        // The registry refuses it: no server provides app instances.
        api::DeviceEnvironment::Instance => DeviceEnvironment::Instance,
    }
}

fn seconds(value: u64) -> i64 {
    i64::try_from(value).unwrap_or(i64::MAX)
}

fn devices_reply(call: &Call) -> OperationResult {
    let host = host(call)?;
    OperationReply::json(&api::AppiumDevicesResponse {
        devices: host.registry().devices()?.into_iter().map(|saved| device(host, saved)).collect(),
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn devices(call: Call) -> OperationResult {
    devices_reply(&call)
}

async fn add_device(call: Call) -> OperationResult {
    let request: api::AddAppiumDeviceRequest = call.body()?;
    host(&call)?.registry().add_device(NewAppiumDevice {
        name: request.name,
        server: request.server,
        platform: trail_wire::device_platform(request.platform),
        environment: environment(request.environment),
        model: request.model,
        os_version: request.os_version,
        app: request.app,
        capabilities: request.capabilities.unwrap_or_default().into_iter().collect(),
        idle_limit_seconds: request.idle_limit_seconds.map(|limit| u64::try_from(limit).unwrap_or(0)),
    })?;
    call.application().runtime().invalidate_device_catalog();
    devices_reply(&call)
}

async fn remove_device(call: Call) -> OperationResult {
    let request: api::AppiumDeviceRequest = call.body()?;
    let host = host(&call)?;
    let device_id = call.device_in_any_state(&request.device_id).await?;
    host.remove_device(&device_id)?;
    call.application().runtime().invalidate_device_catalog();
    devices_reply(&call)
}
