//! What Windows still needs before an iPhone is reached by cable, and the steps that give it.

use std::fs::{File, OpenOptions};
use std::io;
use std::os::windows::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DevicePlatform, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    PlatformComponentFact, PlatformSetupBlock, PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupLicense,
    PlatformSetupPhase, PlatformSetupProgress, PlatformSetupProgressSink, PlatformSetupProvider, PlatformSetupReason,
    PlatformSetupRunError, PlatformSetupRunFailure, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep,
    PlatformSetupStepKind,
};
use trail_ios_device_link::IosUsbService;
use trail_logging::{Area, LogValue, Logger};
use trail_setup_download::{
    PackageDownload, PackageDownloadError, PackageDownloader, PackageHttpTransport, ReqwestTransport, file_size,
    remove_logged,
};
use trail_windows::AdministratorAccess;

use crate::host::{AppleUsbHost, WindowsAppleUsbHost};
use crate::installer_source::{AppleInstallerSource, AppleWebsite, is_apple};

static LOG: Logger = Logger::new(Area::Ios, "device.setup");

pub(crate) const SERVICE: &str = "apple-usb-service";
pub(crate) const DRIVER: &str = "apple-usb-driver";
pub(crate) const LICENSE: &str = "apple-itunes";
const LICENSE_TEXT: &str = "iTunes for Windows is covered by Apple's own license, which Trail does not copy. Read it at:
https://www.apple.com/legal/sla/docs/iTunesWindows.pdf

Trail downloads iTunes for Windows from Apple and installs only Apple Mobile Device Support from it, the service that reaches an iPhone by cable.";

const APPLE: &str = "Apple Inc.";
const INSTALLER: &str = "iTunes64Setup.exe";
const PACKAGE: &str = "AppleMobileDeviceSupport64.msi";
/// What the plan says before Apple is asked; the download then follows Apple's own number.
const USUAL_DOWNLOAD: i64 = 203_000_000;
/// The installer, what it unpacks to and the service installed.
const PEAK_DISK: i64 = 550_000_000;
/// The service answers some seconds after its installer ends.
const START_TIMEOUT: Duration = Duration::from_secs(30);
/// Between two progress reports: the service wakes its observers on every one.
const PROGRESS_GRANULARITY: i64 = 256 * 1024;

/// Windows Installer: done, and done with a restart left for later.
const INSTALLED: [u32; 3] = [0, 3010, 1641];
/// The service was started by someone else meanwhile.
const ALREADY_RUNNING: u32 = 1056;

const FILE_SHARE_READ: u32 = 1;

/// What the provider is made of.
pub struct IosDeviceSetupParts {
    /// Trail's own folder for the download; emptied when the setup ends.
    pub folder: PathBuf,
    pub host: Arc<dyn AppleUsbHost>,
    pub source: Arc<dyn AppleInstallerSource>,
    pub transport: Arc<dyn PackageHttpTransport>,
    pub start_timeout: Duration,
}

impl IosDeviceSetupParts {
    pub fn new(folder: impl Into<PathBuf>) -> Self {
        Self {
            folder: folder.into(),
            host: Arc::new(WindowsAppleUsbHost),
            source: Arc::new(AppleWebsite),
            transport: Arc::new(ReqwestTransport),
            start_timeout: START_TIMEOUT,
        }
    }
}

/// Setup of a physical iPhone on Windows. A missing service is `download` then `install`; a stopped
/// one is `install` alone, which starts it.
pub struct IosDevicePlatformSetupProvider {
    folder: PathBuf,
    host: Arc<dyn AppleUsbHost>,
    source: Arc<dyn AppleInstallerSource>,
    downloader: PackageDownloader,
    start_timeout: Duration,
}

impl IosDevicePlatformSetupProvider {
    pub fn new(parts: IosDeviceSetupParts) -> Self {
        Self {
            folder: parts.folder,
            host: parts.host,
            source: parts.source,
            downloader: PackageDownloader::new(parts.transport, PackageDownloader::DEFAULT_CHUNK_SIZE, is_apple),
            start_timeout: parts.start_timeout,
        }
    }

    fn installer(&self) -> PathBuf {
        self.folder.join(INSTALLER)
    }

    async fn download(
        &self,
        input: &PlatformSetupRunInput,
        progress: &PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        if !input.accepted_licenses.iter().any(|id| id == LICENSE) {
            return Err(failed(PlatformSetupFailureClass::Unknown, "Apple's license was not accepted"));
        }
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Preparing));
        let current = self.source.current().await.map_err(|error| download_failure(&error))?;
        let installer = self.installer();
        // Left by a setup whose administrator question went unanswered.
        if file_size(&installer) == current.size_bytes && self.signed_by_apple(&installer).await.is_ok() {
            return Ok(());
        }
        let download = PackageDownload {
            partial_path: self.folder.join(partial_name(&current.url)),
            url: current.url,
            expected_size: current.size_bytes,
            expected_sha1: None,
            destination_path: installer.clone(),
        };
        self.forget_other_partials(&download.partial_path);
        let resumed_from = Some(file_size(&download.partial_path)).filter(|size| *size > 0);
        let state = Mutex::new((resumed_from, None::<i64>));
        let report = |done: i64, total: i64| {
            let resumed_from_bytes = {
                let mut state = state.lock().unwrap_or_else(PoisonError::into_inner);
                if done < total && state.1.is_some_and(|last| done - last < PROGRESS_GRANULARITY) {
                    return;
                }
                state.1 = Some(done);
                state.0.take()
            };
            progress(PlatformSetupProgress {
                phase: PlatformSetupPhase::Downloading,
                bytes_done: Some(done),
                bytes_total: Some(total),
                resumed_from_bytes,
            });
        };
        self.downloader.download(&download, &report).await.map_err(|error| download_failure(&error))?;
        if let Err(error) = self.signed_by_apple(&installer).await {
            remove_logged(&installer, &LOG, "Refused download could not be removed", "signature");
            return Err(error);
        }
        Ok(())
    }

    async fn signed_by_apple(&self, path: &Path) -> Result<File, PlatformSetupRunFailure> {
        let (host, path) = (self.host.clone(), path.to_path_buf());
        blocking(move || held_if_signed_by_apple(host.as_ref(), &path)).await
    }

    /// A partial of another version of the installer is never resumed.
    fn forget_other_partials(&self, partial: &Path) {
        let Ok(entries) = std::fs::read_dir(&self.folder) else { return };
        for path in entries.flatten().map(|entry| entry.path()) {
            if path != partial && path.extension().is_some_and(|extension| extension == "part") {
                remove_logged(&path, &LOG, "Old partial download could not be removed", "another version");
            }
        }
    }

    async fn install(&self, progress: &PlatformSetupProgressSink) -> Result<(), PlatformSetupRunFailure> {
        progress(PlatformSetupProgress::new(PlatformSetupPhase::Installing));
        // Subscribed before the service can start, so its start is never missed.
        let mut changes = self.host.changes();
        match self.host.support().service {
            Some(IosUsbService::Running) => return Ok(()),
            Some(IosUsbService::Stopped) => self.start_service().await?,
            Some(IosUsbService::Missing) | None => {
                self.install_package().await?;
                // Installed as set to start by itself; only waited for.
            }
        }
        let running = async {
            while self.host.support().service != Some(IosUsbService::Running) {
                if changes.next().await.is_none() {
                    return false;
                }
            }
            true
        };
        if !matches!(tokio::time::timeout(self.start_timeout, running).await, Ok(true)) {
            return Err(failed(PlatformSetupFailureClass::Tool, "Apple Mobile Device Service did not start"));
        }
        self.empty_folder();
        Ok(())
    }

    async fn install_package(&self) -> Result<(), PlatformSetupRunFailure> {
        let installer = self.installer();
        let unpacked = self.folder.join("unpacked");
        remove_logged(&unpacked, &LOG, "Earlier unpacked files could not be removed", "a new setup");
        let held = self.signed_by_apple(&installer).await?;
        // Apple's installer unpacks nothing, and says it did, when the folder is not there.
        std::fs::create_dir_all(&unpacked)
            .map_err(|error| failed(PlatformSetupFailureClass::Unknown, format!("the unpacking folder: {error}")))?;
        self.host
            .unpack(&installer, &unpacked)
            .await
            .map_err(|error| failed(PlatformSetupFailureClass::Tool, format!("unpacking: {error}")))?;
        drop(held);
        let (host, package) = (self.host.clone(), unpacked.join(PACKAGE));
        // Runs to its end even when the setup is cancelled: an installer is never cut in the middle.
        let code = blocking(move || {
            let _held = held_if_signed_by_apple(host.as_ref(), &package)?;
            host.install(&package).map_err(|error| administrator_failure(&error))
        })
        .await?;
        if INSTALLED.contains(&code) {
            return Ok(());
        }
        Err(failed(PlatformSetupFailureClass::Tool, format!("Windows Installer ended with {code}")))
    }

    async fn start_service(&self) -> Result<(), PlatformSetupRunFailure> {
        let host = self.host.clone();
        let code = blocking(move || host.start_service().map_err(|error| administrator_failure(&error))).await?;
        if code == 0 || code == ALREADY_RUNNING {
            return Ok(());
        }
        Err(failed(PlatformSetupFailureClass::Tool, format!("starting the service ended with {code}")))
    }

    fn empty_folder(&self) {
        remove_logged(&self.folder, &LOG, "Setup files could not be removed", "setup ended");
    }

    fn plan(&self, kinds: &[PlatformSetupStepKind]) -> Vec<PlatformSetupStep> {
        let blocked_by = (self.host.administrator_access() == AdministratorAccess::Unreachable)
            .then_some(PlatformSetupBlock::Toolchain { reason: PlatformSetupReason::AdministratorUnreachable });
        kinds
            .iter()
            .map(|kind| {
                let mut step = PlatformSetupStep::new(*kind);
                step.component = Some(SERVICE.to_owned());
                step.blocked_by.clone_from(&blocked_by);
                if *kind == PlatformSetupStepKind::Download {
                    step.download_bytes = Some(USUAL_DOWNLOAD);
                    step.peak_disk_bytes = Some(PEAK_DISK);
                }
                step
            })
            .collect()
    }
}

#[async_trait]
impl PlatformSetupProvider for IosDevicePlatformSetupProvider {
    fn platform(&self) -> DevicePlatform {
        DevicePlatform::Ios
    }

    async fn detect(&self) -> PlatformSetupEntry {
        use PlatformSetupStepKind::{Download, Install};
        let support = self.host.support();
        let (status, reason, steps): (_, _, &[_]) = match support.service {
            Some(IosUsbService::Running) => (PlatformSetupStatus::Ready, None, &[]),
            Some(IosUsbService::Stopped) => {
                (PlatformSetupStatus::NeedsAction, Some(PlatformSetupReason::AppleUsbServiceStopped), &[Install])
            }
            Some(IosUsbService::Missing) => (
                PlatformSetupStatus::NeedsAction,
                Some(PlatformSetupReason::AppleUsbServiceMissing),
                &[Download, Install],
            ),
            None => (PlatformSetupStatus::Checking, None, &[]),
        };
        let mut entry = PlatformSetupEntry::new(DevicePlatform::Ios, status);
        entry.reason = reason;
        entry.plan = self.plan(steps);
        if steps.contains(&Download) {
            entry.licenses = vec![PlatformSetupLicense { id: LICENSE.to_owned(), accepted: false }];
        }
        let component = |id: &str, installed| PlatformComponentFact {
            distribution: None,
            id: id.to_owned(),
            installed,
            version: None,
            path: None,
        };
        if let Some(service) = support.service {
            entry.components.push(component(SERVICE, service != IosUsbService::Missing));
        }
        // Only a device plugged in shows whose driver Windows gives it.
        entry.components.extend(support.device_driver.map(|installed| component(DRIVER, installed)));
        entry
    }

    fn changes(&self) -> EventStream<()> {
        self.host.changes()
    }

    async fn run(
        &self,
        step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: PlatformSetupProgressSink,
    ) -> Result<(), PlatformSetupRunFailure> {
        match step {
            PlatformSetupStepKind::Download => self.download(&input, &progress).await,
            PlatformSetupStepKind::Install => self.install(&progress).await,
            PlatformSetupStepKind::Remove => {
                return Err(trail_device::PlatformSetupRunError::failed(
                    trail_device::PlatformSetupFailureClass::Tool,
                    "This platform does not support removal.",
                )
                .into());
            }
            PlatformSetupStepKind::CreateDevice => {
                Err(failed(PlatformSetupFailureClass::Unknown, "a physical iPhone is not created"))
            }
        }
    }

    async fn license_text(&self, id: &str) -> TrailResult<String> {
        if id == LICENSE {
            return Ok(LICENSE_TEXT.to_owned());
        }
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "This platform has no license with that id.")
            .detail("reason", "not_listed")
            .detail("platform", DevicePlatform::Ios.as_str())
            .detail("id", id))
    }

    async fn discard_partial_work(&self) {
        self.empty_folder();
    }
}

/// The file, open so that nobody can change or replace it while it is held, once Apple's signature on
/// it was checked: what an administrator then runs is what was checked.
fn held_if_signed_by_apple(host: &dyn AppleUsbHost, path: &Path) -> Result<File, PlatformSetupRunFailure> {
    let held = OpenOptions::new().read(true).share_mode(FILE_SHARE_READ).open(path).map_err(|error| {
        failed(PlatformSetupFailureClass::Unknown, format!("Apple's file could not be opened: {error}"))
    })?;
    match host.signing_organization(path) {
        Ok(organization) if organization == APPLE => Ok(held),
        Ok(other) => Err(failed(PlatformSetupFailureClass::Integrity, format!("signed by {other}"))),
        Err(error) => Err(failed(PlatformSetupFailureClass::Integrity, format!("signature: {error}"))),
    }
}

/// Apple serves each version from a folder of its own, so the folder tells the partials apart.
fn partial_name(url: &reqwest::Url) -> String {
    let folder = url.path().rsplit('/').nth(1).unwrap_or_default();
    let name: String =
        folder.chars().map(|letter| if letter.is_ascii_alphanumeric() { letter } else { '-' }).take(100).collect();
    format!("{name}.part")
}

async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> Result<T, PlatformSetupRunFailure> + Send + 'static,
) -> Result<T, PlatformSetupRunFailure> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| failed(PlatformSetupFailureClass::Unknown, format!("setup step ended early: {error}")))?
}

/// The person's no to Windows ends the setup as cancelled, not as a failure.
fn administrator_failure(error: &io::Error) -> PlatformSetupRunFailure {
    if error.kind() == io::ErrorKind::PermissionDenied {
        LOG.debug("The administrator question was refused", &[("error", LogValue::error(error))]);
        return TrailError::new(TrailErrorCode::Cancelled, "Windows was not given an administrator.").into();
    }
    failed(PlatformSetupFailureClass::Tool, error.to_string())
}

fn download_failure(error: &PackageDownloadError) -> PlatformSetupRunFailure {
    let name = error.failure_class_name();
    let class = PlatformSetupFailureClass::ALL.iter().copied().find(|class| class.as_str() == name);
    failed(class.unwrap_or(PlatformSetupFailureClass::Unknown), error.to_string())
}

fn failed(class: PlatformSetupFailureClass, detail: impl Into<String>) -> PlatformSetupRunFailure {
    PlatformSetupRunError::failed(class, detail).into()
}
