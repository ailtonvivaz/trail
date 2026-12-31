//! App-scoped, read-only diagnostics on a physical device. A stop receipt, never a socket
//! closing, clears the recovery record.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio::sync::Mutex;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_host::DaemonSecureFile;
use trail_ios_device_contracts::{
    IosDeviceAppDetails, IosDeviceProcess, IosDeviceServices, IosDeviceSharedReads, IosDeviceStateToolsConnection,
    IosHttpArchiveService, IosHttpTarget,
};
use trail_logging::{Area, Logger};
use trail_network::{DebugTraffic, NetworkProxyObservation, http_archive_entry};
use trail_session::SessionGenerationEvent;
use trail_tools::{
    DebugNetworkToolProvider, SessionGenerationCompanion, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};
use uuid::Uuid;

use crate::IosDeviceToolsProvider;

const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
static LOG: Logger = Logger::new(Area::Ios, "http-archive");

fn refusal(reason: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("reason", reason)
}

fn unavailable() -> TrailError {
    refusal("ios_http_unavailable", "Trail can’t verify isolated HTTP recording on this device. Use a simulator.")
}

fn pending() -> TrailError {
    refusal("ios_http_cleanup_pending", "HTTP recording may still be on. Reconnect the device to stop it.")
        .retryable(true)
}

fn disconnected() -> TrailError {
    refusal("ios_http_disconnected", "HTTP inspection ended. Open the selected app and start again.").retryable(true)
}

fn check_app(id: &str, app: &IosDeviceAppDetails) -> TrailResult<()> {
    if id.is_empty()
        || id != app.bundle_identifier
        || app.application_type.as_deref() != Some("User")
        || app.get_task_allow != Some(true)
        || app.beta_reports_active == Some(true)
        || app.signer_identity.as_deref() == Some("Apple iPhone OS Application Signing")
    {
        return Err(refusal(
            "ios_app_not_debuggable",
            "Select your own app signed for development. App Store and TestFlight builds can’t be inspected.",
        ));
    }
    Ok(())
}

fn path(value: &str) -> Option<String> {
    let value = match value.strip_prefix("file://") {
        Some(url) => percent_encoding::percent_decode_str(url).decode_utf8().ok()?.into_owned(),
        None => value.to_owned(),
    };
    let value = value.strip_prefix("/private/").map_or(value.clone(), |s| format!("/{s}"));
    if !value.starts_with('/') || value.split('/').any(|s| matches!(s, "." | "..")) {
        return None;
    }
    Some(value)
}

fn process(app: &IosDeviceAppDetails, processes: Vec<IosDeviceProcess>) -> TrailResult<IosHttpTarget> {
    let bundle = app.path.as_deref().and_then(path).ok_or_else(unavailable)?;
    let root = bundle.trim_end_matches('/');
    if !root.ends_with(".app") {
        return Err(unavailable());
    }
    let mut matches = processes.into_iter().filter_map(|p| {
        let executable = path(p.executable.as_deref()?)?;
        let file = executable.strip_prefix(root)?.strip_prefix('/')?;
        (p.pid > 0 && !file.is_empty() && !file.contains('/')).then_some(IosHttpTarget {
            application_id: app.bundle_identifier.clone(),
            executable,
            pid: p.pid,
        })
    });
    match (matches.next(), matches.next()) {
        (Some(target), None) => Ok(target),
        (None, _) => Err(refusal("ios_app_not_running", "Open the selected app on the device and start again.")),
        _ => Err(unavailable()),
    }
}

async fn target(services: &dyn IosDeviceServices, id: &str) -> TrailResult<IosHttpTarget> {
    let app = services.app_details(id).await.map_err(|_| unavailable())?;
    check_app(id, &app)?;
    process(&app, services.running_processes().await.map_err(|_| unavailable())?)
}

#[derive(Clone, Default)]
pub(crate) struct Archives {
    pub(crate) directory: Option<PathBuf>,
    // Serialize admission and cleanup for one device, including its passive reconnect observer.
    devices: Arc<Mutex<HashMap<DeviceId, Arc<Mutex<Record>>>>>,
}

pub(crate) struct Record {
    file: PathBuf,
    active: Option<(String, u64)>,
    reserved: Option<Uuid>,
}

impl Archives {
    pub(crate) async fn record(&self, device: &DeviceId) -> TrailResult<Arc<Mutex<Record>>> {
        let directory = self.directory.as_ref().ok_or_else(unavailable)?;
        let mut devices = self.devices.lock().await;
        Ok(devices
            .entry(device.clone())
            .or_insert_with(|| {
                let file = directory.join(format!("{:x}", Sha256::digest(device.as_str().as_bytes())));
                Arc::new(Mutex::new(Record { file, active: None, reserved: None }))
            })
            .clone())
    }
}

impl Record {
    fn read(&self) -> TrailResult<Option<Uuid>> {
        // A missing or unreadable recovery file must never suppress a live stop.
        if let Some(id) = self.reserved {
            return Ok(Some(id));
        }
        if !self.file.try_exists().map_err(|_| pending())? {
            return Ok(None);
        }
        let bytes = DaemonSecureFile::read_user_only(&self.file, 16).map_err(|_| pending())?;
        Uuid::from_slice(&bytes).map(Some).map_err(|_| pending())
    }

    fn reserve(&mut self, generation: (String, u64)) -> TrailResult<Uuid> {
        let id = Uuid::new_v4();
        DaemonSecureFile::prepare_directory(self.file.parent().ok_or_else(unavailable)?).map_err(|_| unavailable())?;
        DaemonSecureFile::write_atomically(id.as_bytes(), &self.file).map_err(|_| unavailable())?;
        self.active = Some(generation);
        self.reserved = Some(id);
        Ok(id)
    }

    async fn finish(&mut self, service: &dyn IosHttpArchiveService, id: Uuid) -> TrailResult<()> {
        self.active = None;
        self.reserved = Some(id);
        tokio::time::timeout(CONTROL_TIMEOUT, service.stop(&id.to_string()))
            .await
            .map_err(|_| pending())?
            .map_err(|_| pending())?;
        self.reserved = None;
        DaemonSecureFile::remove_if_present(&self.file).map_err(|_| pending())
    }

    pub(crate) async fn recover(&mut self, service: &dyn IosHttpArchiveService) -> TrailResult<()> {
        if let Some(id) = self.read()? {
            self.finish(service, id).await?;
        }
        Ok(())
    }
}

struct Archive {
    service: Arc<dyn IosHttpArchiveService>,
    id: Uuid,
    target: IosHttpTarget,
    record: Arc<Mutex<Record>>,
}

#[async_trait]
impl DebugTraffic for Archive {
    async fn next(&self) -> TrailResult<Vec<NetworkProxyObservation>> {
        let (target, bytes) = self.service.next(&self.id.to_string()).await.map_err(|_| disconnected())?;
        if target != self.target {
            return Err(disconnected());
        }
        http_archive_entry(&bytes, &Uuid::new_v4().to_string()).map_err(|_| disconnected())
    }

    async fn stop(&self) -> TrailResult<()> {
        let mut record = self.record.lock().await;
        if record.read()? == Some(self.id) {
            record.finish(self.service.as_ref(), self.id).await?;
        }
        Ok(())
    }
}

fn services(connection: &dyn IosDeviceStateToolsConnection) -> TrailResult<Arc<dyn IosDeviceServices>> {
    Ok(IosDeviceSharedReads::base_of(&connection.device_services().map_err(|_| unavailable())?))
}

pub(crate) fn capability(available: bool) -> ToolCapabilityAvailability {
    let (status, diagnostic) = if available {
        (ToolCapabilityStatus::Ready, None)
    } else {
        let reason = trail_device::SafeDiagnostic::new("ios_http_unavailable", unavailable().message, Vec::new());
        (ToolCapabilityStatus::Unavailable, Some(reason))
    };
    ToolCapabilityAvailability::new(
        ToolCapabilityId::Network,
        status,
        vec![ToolOperationAvailability::new("inspect", status, diagnostic.clone())],
        diagnostic,
    )
}

impl IosDeviceToolsProvider {
    pub fn with_http_cleanup(mut self, directory: PathBuf) -> Self {
        self.archives.directory = Some(directory);
        self
    }

    pub(crate) async fn can_inspect_http(&self, context: &ToolSessionContext) -> bool {
        if self.archives.directory.is_none() {
            return false;
        }
        context
            .access
            .with_platform_connection::<dyn IosDeviceStateToolsConnection, _, _, _>(|connection| async move {
                Ok(capability_of::<dyn IosHttpArchiveService, _>(&services(&*connection)?).is_some())
            })
            .await
            .unwrap_or_else(|_| {
                LOG.debug("HTTP archive service unavailable", &[]);
                false
            })
    }
}

#[async_trait]
impl DebugNetworkToolProvider for IosDeviceToolsProvider {
    async fn inspect_http(
        &self,
        application_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<Arc<dyn DebugTraffic>> {
        self.require_ios_device(context)?;
        let record = self.archives.record(context.device_id()).await?;
        let generation = (context.session_id().to_owned(), context.generation());
        context
            .access
            .with_platform_connection::<dyn IosDeviceStateToolsConnection, _, _, _>(|connection| async move {
                start(services(&*connection)?, application_id, generation, record).await
            })
            .await
    }
}

pub(crate) async fn start(
    services: Arc<dyn IosDeviceServices>,
    app: &str,
    generation: (String, u64),
    record: Arc<Mutex<Record>>,
) -> TrailResult<Arc<dyn DebugTraffic>> {
    let mut state = record.lock().await;
    let service = capability_of::<dyn IosHttpArchiveService, _>(&services);
    if state.read()?.is_some() {
        state.recover(service.as_deref().ok_or_else(pending)?).await?;
    }
    let selected = target(&*services, app).await?;
    let service = service.ok_or_else(unavailable)?;
    service
        .authorize(&selected)
        .await
        .map_err(|_| refusal("ios_app_not_debuggable", "Select your own app signed for development and try again."))?;
    let id = state.reserve(generation)?;
    let result = tokio::time::timeout(CONTROL_TIMEOUT, async {
        service.start(&id.to_string(), &selected).await.map_err(|_| unavailable())?;
        if target(&*services, app).await? != selected {
            return Err(disconnected());
        }
        Ok(())
    })
    .await
    .unwrap_or_else(|_| Err(disconnected()));
    if let Err(error) = result {
        state.finish(&*service, id).await?;
        return Err(error);
    }
    drop(state);
    Ok(Arc::new(Archive { service, id, target: selected, record }))
}

#[async_trait]
impl SessionGenerationCompanion for IosDeviceToolsProvider {
    fn namespace(&self) -> DeviceNamespace {
        DeviceNamespace::IosDevice
    }

    async fn run_companion(&self, mut generations: EventStream<SessionGenerationEvent>) {
        while let Some(event) = generations.next().await {
            let SessionGenerationEvent::Ready(access) = event else { continue };
            let result = async {
                let record = self.archives.record(access.device_id()).await?;
                let mut state = record.lock_owned().await;
                if state.active == Some((access.session_id().to_owned(), access.generation()))
                    || state.read()?.is_none()
                {
                    return Ok(());
                }
                access
                    .with_platform_connection::<dyn IosDeviceStateToolsConnection, _, _, _>(|connection| async move {
                        let service = capability_of::<dyn IosHttpArchiveService, _>(&services(&*connection)?)
                            .ok_or_else(pending)?;
                        state.recover(&*service).await
                    })
                    .await
            }
            .await;
            if result.is_err() {
                LOG.debug("HTTP archive cleanup remains pending", &[]);
            }
        }
    }
}
