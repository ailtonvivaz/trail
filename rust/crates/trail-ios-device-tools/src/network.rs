//! Read-only HTTP diagnostics of one app on a physical device. The device records the app's process, and what it still
//! sends of others is dropped before it gets here. The device's answer to a stop, never a closed connection, clears the
//! recovery record; what a lost connection left on is turned off when the device comes back.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio::sync::{Mutex, mpsc, watch};
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_host::DaemonSecureFile;
use trail_ios_device_contracts::{
    IosDeviceAppDetails, IosDeviceChannel, IosDeviceChannelEvent, IosDeviceProcess, IosDeviceServiceFailure,
    IosDeviceServiceName, IosDeviceServices, IosDeviceSharedReads, IosDeviceStateToolsConnection,
    IosHttpArchiveService,
};
use trail_logging::{Area, LogValue, Logger};
use trail_network::{DebugTraffic, NetworkProxyObservation, http_archive_entry};
use trail_session::SessionGenerationEvent;
use trail_tools::{
    DebugNetworkToolProvider, SessionGenerationCompanion, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};
use uuid::Uuid;

use crate::IosDeviceToolsProvider;

/// Bytes of entries that may wait for the journal. An app that gets further ahead ends the inspection rather than
/// have some of its requests missing without a word.
const MAX_WAITING_BYTES: usize = 64 * 1024 * 1024;
static LOG: Logger = Logger::new(Area::Ios, "http-archive");

fn refusal(reason: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("reason", reason)
}

fn unavailable() -> TrailError {
    refusal(
        "ios_http_unavailable",
        "This device can’t record HTTP requests now. Unlock it, check that Developer Mode is on and try again.",
    )
}

fn refused(what: &'static str, error: &IosDeviceServiceFailure) -> TrailError {
    LOG.debug(what, &[("error", LogValue::error(error))]);
    unavailable()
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
            "iOS records HTTP requests only for apps signed for development. Install a development build of this app; App Store and TestFlight builds can’t be inspected.",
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

#[derive(PartialEq, Eq)]
struct Target {
    executable: String,
    pid: u32,
}

fn process(app: &IosDeviceAppDetails, processes: Vec<IosDeviceProcess>) -> TrailResult<Target> {
    let bundle = app.path.as_deref().and_then(path).ok_or_else(unavailable)?;
    let root = bundle.trim_end_matches('/');
    if !root.ends_with(".app") {
        return Err(unavailable());
    }
    let mut matches = processes.into_iter().filter_map(|p| {
        let executable = path(p.executable.as_deref()?)?;
        let file = executable.strip_prefix(root)?.strip_prefix('/')?;
        (p.pid > 0 && !file.is_empty() && !file.contains('/')).then_some(Target { executable, pid: p.pid })
    });
    match (matches.next(), matches.next()) {
        (Some(target), None) => Ok(target),
        (None, _) => Err(refusal("ios_app_not_running", "Open the selected app on the device and start again.")),
        _ => Err(unavailable()),
    }
}

async fn target(services: &dyn IosDeviceServices, id: &str) -> TrailResult<Target> {
    let app = services.app_details(id).await.map_err(|error| match error {
        IosDeviceServiceFailure::Refused(_) => {
            TrailError::new(TrailErrorCode::ApplicationNotInstalled, format!("{id} is not installed on this iPhone."))
                .detail("applicationId", id)
        }
        error => refused("reading the app failed", &error),
    })?;
    check_app(id, &app)?;
    process(&app, services.running_processes().await.map_err(|error| refused("reading the processes failed", &error))?)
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
    released: watch::Sender<()>,
}

impl Archives {
    pub(crate) async fn record(&self, device: &DeviceId) -> TrailResult<Arc<Mutex<Record>>> {
        let directory = self.directory.as_ref().ok_or_else(unavailable)?;
        let mut devices = self.devices.lock().await;
        Ok(devices
            .entry(device.clone())
            .or_insert_with(|| {
                let file = directory.join(format!("{:x}", Sha256::digest(device.as_str().as_bytes())));
                Arc::new(Mutex::new(Record { file, active: None, reserved: None, released: watch::Sender::new(()) }))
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

    /// Ends recording `id`: through `recording` while it is open, else on the device without it.
    async fn finish(
        &mut self,
        service: &dyn IosHttpArchiveService,
        id: Uuid,
        recording: Option<Arc<dyn IosDeviceChannel>>,
    ) -> TrailResult<()> {
        self.active = None;
        self.reserved = Some(id);
        let stopped = match recording {
            Some(recording) => closed(&*recording, "HTTP recording did not confirm its stop").await,
            None => false,
        };
        if !stopped {
            service.clear_http_archive().await.map_err(|error| {
                LOG.debug("HTTP recording not turned off", &[("error", LogValue::error(&error))]);
                pending()
            })?;
        }
        self.release()
    }

    /// Nothing is on for this record.
    fn release(&mut self) -> TrailResult<()> {
        self.active = None;
        self.reserved = None;
        DaemonSecureFile::remove_if_present(&self.file).map_err(|_| pending())?;
        self.released.send_replace(());
        Ok(())
    }

    pub(crate) async fn recover(&mut self, service: &dyn IosHttpArchiveService) -> TrailResult<()> {
        if let Some(id) = self.read()? {
            self.finish(service, id, None).await?;
        }
        Ok(())
    }
}

async fn closed(channel: &dyn IosDeviceChannel, failed: &'static str) -> bool {
    match channel.close().await {
        Ok(()) => true,
        Err(error) => {
            LOG.debug(failed, &[("error", LogValue::error(&error))]);
            false
        }
    }
}

enum Heard {
    Entry(Vec<u8>),
    /// The recording is over, or its process is.
    Ended,
}

/// A recording and the watch of its process.
type Open = (Arc<dyn IosDeviceChannel>, Arc<dyn IosDeviceChannel>);

struct Archive {
    service: Arc<dyn IosHttpArchiveService>,
    id: Uuid,
    record: Arc<Mutex<Record>>,
    /// Until the stop.
    open: Mutex<Option<Open>>,
    heard: Mutex<mpsc::UnboundedReceiver<Heard>>,
    waiting: Arc<AtomicUsize>,
}

#[async_trait]
impl DebugTraffic for Archive {
    async fn next(&self) -> TrailResult<Vec<NetworkProxyObservation>> {
        let mut heard = self.heard.lock().await;
        loop {
            let Some(Heard::Entry(entry)) = heard.recv().await else { return Err(disconnected()) };
            self.waiting.fetch_sub(entry.len(), Ordering::AcqRel);
            match http_archive_entry(&entry, &Uuid::new_v4().to_string()) {
                Ok(observations) => return Ok(observations),
                // Not an HTTP exchange, or one this version cannot read: the others still count.
                Err(_) => LOG.debug("HTTP entry left out", &[("bytes", LogValue::public(entry.len()))]),
            }
        }
    }

    async fn stop(&self) -> TrailResult<()> {
        let mut record = self.record.lock().await;
        let recording = match self.open.lock().await.take() {
            Some((recording, process)) => {
                closed(&*process, "the watch of an inspected process did not close").await;
                Some(recording)
            }
            None => None,
        };
        if record.read()? == Some(self.id) {
            return record.finish(self.service.as_ref(), self.id, recording).await;
        }
        // Turned off already, on another connection.
        if let Some(recording) = recording {
            closed(&*recording, "a recording that was turned off did not close").await;
        }
        Ok(())
    }

    async fn turned_off(&self) {
        let mut released = self.record.lock().await.released.subscribe();
        // An unreadable record says nothing: wait for the next release.
        while !matches!(self.record.lock().await.read(), Ok(id) if id != Some(self.id)) {
            if released.changed().await.is_err() {
                return std::future::pending().await;
            }
        }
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
                // Without the developer disk image the device lists no instruments service, the one that records.
                Ok(connection.offered_services().iter().any(|name| name == IosDeviceServiceName::INSTRUMENTS)
                    && capability_of::<dyn IosHttpArchiveService, _>(&services(&*connection)?).is_some())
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
    let (sender, heard) = mpsc::unbounded_channel();
    // The device gives the number of a process that ended to another one: the inspection ends with its process.
    let exited = sender.clone();
    let process = services
        .open_termination_monitor(
            selected.pid,
            Arc::new(move |event| {
                if !matches!(event, IosDeviceChannelEvent::Issue(_)) {
                    // Nobody listens once the inspection stopped.
                    exited.send(Heard::Ended).ok();
                }
            }),
        )
        .await
        .map_err(|error| refused("the app's process can't be watched", &error))?;
    let id = match state.reserve(generation) {
        Ok(id) => id,
        Err(error) => {
            closed(&*process, "the watch of an inspected process did not close").await;
            return Err(error);
        }
    };
    let waiting = Arc::new(AtomicUsize::new(0));
    let queued = waiting.clone();
    let opened = service
        .open_http_archive(
            selected.pid,
            Arc::new(move |event| {
                let heard = match event {
                    IosDeviceChannelEvent::Element(entry) => {
                        if queued.fetch_add(entry.len(), Ordering::AcqRel) + entry.len() > MAX_WAITING_BYTES {
                            LOG.debug("HTTP entries came faster than they were read", &[]);
                            Heard::Ended
                        } else {
                            Heard::Entry(entry)
                        }
                    }
                    IosDeviceChannelEvent::Ended(failure) => {
                        LOG.debug(
                            "HTTP recording ended",
                            &[(
                                "error",
                                LogValue::private(failure.as_ref().map_or("none", |failure| failure.message())),
                            )],
                        );
                        Heard::Ended
                    }
                    IosDeviceChannelEvent::Issue(_) => {
                        LOG.debug("HTTP recording event unreadable", &[]);
                        return;
                    }
                };
                sender.send(heard).ok();
            }),
        )
        .await;
    let (recording, result) = match opened {
        // The app may have been replaced while the recording started.
        Ok(recording) => (
            Some(recording),
            target(&*services, app)
                .await
                .and_then(|current| if current == selected { Ok(()) } else { Err(disconnected()) }),
        ),
        Err(error) => {
            let untouched = matches!(
                error,
                IosDeviceServiceFailure::Unsupported(_)
                    | IosDeviceServiceFailure::BackingOff(_)
                    | IosDeviceServiceFailure::Rejected(_)
            );
            if untouched {
                state.release()?;
            }
            (None, Err(refused("HTTP recording did not start", &error)))
        }
    };
    let recording = match (recording, result) {
        (Some(recording), Ok(())) => recording,
        (recording, result) => {
            closed(&*process, "the watch of an inspected process did not close").await;
            if state.read()?.is_some() {
                state.finish(&*service, id, recording).await?;
            }
            return Err(result.err().unwrap_or_else(unavailable));
        }
    };
    drop(state);
    Ok(Arc::new(Archive {
        service,
        id,
        record,
        open: Mutex::new(Some((recording, process))),
        heard: Mutex::new(heard),
        waiting,
    }))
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
