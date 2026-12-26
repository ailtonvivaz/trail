//! The application operations of a physical iPhone, over `IosDeviceServices`.
//!
//! Policy that lives here:
//! - terminate, uninstall and reset only the app under test (or one Trail installed itself).
//! - uninstall and reset need a confirmation (an App Store or TestFlight app does not come back
//!   through Trail).
//! - reset reinstalls the artifact Trail installed and remembered; without one,
//!   `requires_local_artifact`.
//! - clear data and export have no channel on a physical iPhone (`physical_unsupported`).
//! - install checks the artifact on the Mac first (`ProvisioningPrecheck`). With Xcode on the Mac
//!   it installs through CoreDevice (`IosDeviceHostInstalling`, `devicectl`) from the first
//!   attempt; without it, through the device services. The route is never switched after a failure:
//!   the first one may have reached the device. The device's own refusal is mapped by
//!   `IosDeviceFailureMapper`, the host tool's by `IosDeviceHostInstallFailureMapper`.
//!
//! Nothing here unlocks the device or signs anything.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use trail_application::{
    ApplicationDetails, ApplicationIcon, ApplicationIconUnavailableReason, ApplicationLaunchOptions,
    InstalledApplication,
};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosCoreDeviceInvoking, IosDeviceAppDetails, IosDeviceApplicationPolicy, IosDeviceCallKind,
    IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceHostInstallError, IosDeviceHostInstallResult,
    IosDeviceHostInstalling, IosDeviceInstalledArtifactBook, IosDeviceInstalledArtifactEntry, IosDeviceLaunchedProcess,
    IosDeviceOpenUrl, IosDeviceServiceFailure, IosDeviceServices, IosDeviceSharedReads, IosDeviceSignal,
    IosDeviceSlowLinkTracker,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};

use crate::application_errors::{not_installed, physical_unsupported, refusal, suggesting_xcode};
use crate::application_mapper::IosDeviceApplicationMapper;
use crate::artifact_reader::{IosDeviceArtifactInfo, IosDeviceArtifactReader};
use crate::host_install_failure_mapper::IosDeviceHostInstallFailureMapper;
use crate::provisioning_precheck::{ProvisioningPrecheck, ProvisioningPrecheckResult};

pub(crate) static LOG: Logger = Logger::new(Area::Ios, "device-applications");

/// After SIGTERM, how many times the process list is read before SIGKILL.
const TERMINATION_CHECKS: u32 = 4;

pub type IosDevicePause = Arc<dyn Fn(Duration) -> BoxFuture<'static, ()> + Send + Sync>;
/// Blocking: the provider runs it off the async threads.
pub type IosDeviceArtifactReading = Arc<dyn Fn(&Path) -> TrailResult<IosDeviceArtifactInfo> + Send + Sync>;

pub struct IosDeviceApplicationProviderOptions {
    pub policy: IosDeviceApplicationPolicy,
    pub precheck: ProvisioningPrecheck,
    pub book: Arc<IosDeviceInstalledArtifactBook>,
    pub pause: IosDevicePause,
    pub read_artifact: IosDeviceArtifactReading,
    pub slow_link: Option<Arc<IosDeviceSlowLinkTracker>>,
    pub generation_alive: Arc<dyn Fn() -> bool + Send + Sync>,
    pub host_installer: Option<Arc<dyn IosDeviceHostInstalling>>,
}

impl Default for IosDeviceApplicationProviderOptions {
    fn default() -> Self {
        Self {
            policy: IosDeviceApplicationPolicy::fail_closed(),
            precheck: ProvisioningPrecheck::default(),
            book: Arc::default(),
            pause: Arc::new(|duration| tokio::time::sleep(duration).boxed()),
            read_artifact: Arc::new(IosDeviceArtifactReader::read),
            slow_link: None,
            generation_alive: Arc::new(|| true),
            host_installer: None,
        }
    }
}

pub struct IosDeviceApplicationProvider {
    services: Arc<dyn IosDeviceServices>,
    device_id: DeviceId,
    udid: String,
    options: IosDeviceApplicationProviderOptions,
}

impl IosDeviceApplicationProvider {
    /// The side, in points, of the icon asked of the device.
    pub const ICON_SIDE: i64 = 180;

    pub fn new(
        services: Arc<dyn IosDeviceServices>,
        device_id: DeviceId,
        udid: impl Into<String>,
        options: IosDeviceApplicationProviderOptions,
    ) -> Self {
        Self { services, device_id, udid: udid.into(), options }
    }

    // Read

    pub async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        // Only what the Home Screen shows: hidden system services (≈200 on iOS 27, some without a
        // name) cannot be opened and only clutter the list. Lookups by identifier still include
        // them.
        let apps = self.call(IosDeviceCallKind::Read, self.services.installed_apps(false)).await?;
        let mut listed = Vec::new();
        for app in &apps {
            match IosDeviceApplicationMapper::installed_application(app) {
                Ok(application) => listed.push(application),
                // An entry without an identifier cannot be addressed; the rest is still good.
                Err(error) => LOG.debug(
                    "physical device app entry skipped",
                    &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                ),
            }
        }
        Ok(listed)
    }

    pub async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        let request = self.services.app_icon(application_id, Self::ICON_SIDE);
        let icon = match self.call(IosDeviceCallKind::Read, request).await {
            Ok(icon) => icon,
            Err(error) => return Err(self.explain_refusal(error, application_id).await),
        };
        // A generic icon the device drew for an app with none is not the app's art.
        if icon.is_placeholder {
            return ApplicationIcon::unavailable(application_id, ApplicationIconUnavailableReason::IconNotDeclared);
        }
        ApplicationIcon::new(application_id, "image/png", icon.png)
    }

    pub async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        let request = self.services.app_details(application_id);
        let details = match self.call(IosDeviceCallKind::Read, request).await {
            Ok(details) => details,
            Err(error) => return Err(self.explain_refusal(error, application_id).await),
        };
        let listed = self
            .list_installed_applications()
            .await?
            .into_iter()
            .find(|application| application.application_id == application_id);
        let installed = match listed {
            Some(installed) => installed,
            None => unlisted_application(application_id, &details)?,
        };
        Ok(IosDeviceApplicationMapper::details(&details, installed, include_data_size))
    }

    // Lifecycle

    /// Opens the app, or brings it to the front when it runs (`relaunch` ends the running one
    /// first). Any app may be launched. Returns the process the device answered with (its pid goes
    /// straight to the crash watch, with no process-list reading).
    pub async fn launch_application(
        &self,
        application_id: &str,
        options: &ApplicationLaunchOptions,
    ) -> TrailResult<IosDeviceLaunchedProcess> {
        self.launch(application_id, &options.arguments, options.relaunch).await
    }

    pub async fn activate_application(&self, application_id: &str) -> TrailResult<IosDeviceLaunchedProcess> {
        self.launch(application_id, &[], false).await
    }

    async fn launch(
        &self,
        application_id: &str,
        arguments: &[String],
        terminate_existing: bool,
    ) -> TrailResult<IosDeviceLaunchedProcess> {
        if terminate_existing {
            self.will_terminate(application_id).await;
        }
        let environment = HashMap::new();
        let request = self.services.launch_app(application_id, arguments, &environment, terminate_existing);
        match self.call(IosDeviceCallKind::Change, request).await {
            Ok(process) => Ok(process),
            Err(error) => Err(self.explain_refusal(error, application_id).await),
        }
    }

    /// Only the app under test. SIGTERM first, SIGKILL when the process is still there after a few
    /// reads of the process list. An app that is not running is already terminated.
    pub async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_under_test(application_id, "terminate").await?;
        let Some(path) = self.bundle_path(application_id).await? else {
            return Err(not_installed(application_id));
        };
        let running = self.processes(&path).await?;
        if running.is_empty() {
            return Ok(());
        }
        self.will_terminate(application_id).await;
        for pid in running {
            let request = self.services.signal_process(pid, IosDeviceSignal::Terminate);
            self.call(IosDeviceCallKind::Change, request).await?;
        }
        for check in 0..TERMINATION_CHECKS {
            (self.options.pause)(Duration::from_millis(250 << check.min(2))).await;
            if self.processes(&path).await?.is_empty() {
                return Ok(());
            }
        }
        for pid in self.processes(&path).await? {
            let request = self.services.signal_process(pid, IosDeviceSignal::Kill);
            self.call(IosDeviceCallKind::Change, request).await?;
        }
        Ok(())
    }

    // Install, uninstall, reset

    /// Checks the artifact on the Mac, installs it and remembers it for reset. Returns the bundle
    /// identifier the artifact declares.
    pub async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        let info = self.read_artifact(bundle).await?;
        match self.options.precheck.evaluate(&info.artifact, &self.udid, SystemTime::now()) {
            ProvisioningPrecheckResult::Refused(diagnostic) => return Err(refusal(diagnostic)),
            ProvisioningPrecheckResult::Allowed { warning: Some(warning), .. } => LOG.debug(
                "physical device install precheck warning",
                &[("device", LogValue::id(&self.udid)), ("code", LogValue::private(&warning.code))],
            ),
            ProvisioningPrecheckResult::Allowed { warning: None, .. } => {}
        }
        self.install(bundle).await?;
        if let Some(bundle_identifier) = &info.bundle_identifier {
            self.options.book.remember(bundle_identifier, bundle.to_path_buf(), info.sha256);
        }
        Ok(info.bundle_identifier)
    }

    /// The one step that puts the artifact on the device: CoreDevice through the host's `devicectl`
    /// when it is there, the device services otherwise. A failure ends the install; the other route
    /// is never tried after it.
    async fn install(&self, bundle: &Path) -> TrailResult<()> {
        if let Some(host_installer) = &self.options.host_installer {
            match host_installer.install(bundle, &self.udid).await {
                Ok(IosDeviceHostInstallResult::Installed) => {
                    self.record_success();
                    return Ok(());
                }
                Ok(IosDeviceHostInstallResult::Failed(failure)) => {
                    let error = IosDeviceHostInstallFailureMapper::trail_error(&failure, &self.device_id);
                    LOG.debug(
                        "physical device host install failed",
                        &[
                            ("device", LogValue::id(&self.udid)),
                            ("termination", LogValue::private(&failure.termination)),
                            ("reason", LogValue::private(error.detail_value("reason").unwrap_or_default())),
                            ("stderr", LogValue::private(&failure.standard_error)),
                        ],
                    );
                    return Err(error);
                }
                Ok(IosDeviceHostInstallResult::Unavailable) => {}
                Err(IosDeviceHostInstallError::Interrupted(interruption)) => {
                    LOG.debug(
                        "physical device host install interrupted",
                        &[
                            ("device", LogValue::id(&self.udid)),
                            ("interruption", LogValue::private(format!("{interruption:?}"))),
                        ],
                    );
                    return Err(IosDeviceHostInstallFailureMapper::interruption(interruption, &self.device_id));
                }
                Err(IosDeviceHostInstallError::Unexpected(error)) => {
                    LOG.debug(
                        "physical device host install could not run",
                        &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                    );
                    return Err(error);
                }
            }
        }
        self.call(IosDeviceCallKind::Install, self.services.install_app(bundle)).await.map_err(suggesting_xcode)
    }

    /// Confirmation and app-under-test rules.
    pub async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_under_test(application_id, "uninstall").await?;
        if self.bundle_path(application_id).await?.is_none() {
            return Err(not_installed(application_id));
        }
        self.confirm(
            ConfirmableEffect::APPLICATION_UNINSTALL,
            application_id,
            format!(
                "Uninstalls {application_id} from this iPhone, with its data. An App Store or TestFlight app does \
                 not come back through Trail."
            ),
        )
        .await?;
        self.remove_application(application_id).await?;
        self.options.book.forget(application_id);
        Ok(())
    }

    /// Uninstall, then install again the artifact Trail installed. The app is not opened.
    pub async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_under_test(application_id, "reset").await?;
        let entry = match self.options.book.entry(application_id) {
            Some(entry) if self.artifact_is_intact(&entry).await => entry,
            _ => {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    format!(
                        "Trail has no installed artifact of {application_id} to reset it from. Install the build \
                         through Trail first."
                    ),
                )
                .detail("reason", PhysicalDeviceDiagnostic::RequiresLocalArtifact.as_str())
                .detail("applicationId", application_id));
            }
        };
        self.confirm(
            ConfirmableEffect::APPLICATION_RESET,
            application_id,
            format!("Resets {application_id}: uninstalls it with its data and installs the build Trail installed."),
        )
        .await?;
        self.will_terminate(application_id).await;
        self.remove_application(application_id).await?;
        self.install_application(&entry.url).await?;
        Ok(())
    }

    // Not offered on a physical device

    pub async fn clear_application_data(&self, _application_id: &str) -> TrailResult<()> {
        Err(physical_unsupported("clearApplicationData"))
    }

    pub async fn export_application(&self, _application_id: &str, _directory: &Path) -> TrailResult<Vec<PathBuf>> {
        Err(physical_unsupported("exportApplication"))
    }

    /// Opens `url` in `application_id`, in Safari for http(s), or in the app that declares its
    /// scheme. The URL may carry data: it is never logged.
    pub async fn open_url(&self, url: &str, application_id: Option<&str>) -> TrailResult<()> {
        let bundle = IosDeviceOpenUrl::bundle_identifier(url, application_id, async || {
            self.call(IosDeviceCallKind::Read, self.services.installed_apps(false)).await
        })
        .await??;
        let base = IosDeviceSharedReads::base_of(&self.services);
        let Some(invoker) = capability_of::<dyn IosCoreDeviceInvoking, _>(&base) else {
            return Err(physical_unsupported("openURL"));
        };
        let input = IosDeviceOpenUrl::input(&bundle, url).map_err(|error| {
            LOG.debug("physical device open URL input not encoded", &[("error", LogValue::error(&error))]);
            TrailError::new(TrailErrorCode::Internal, "The open URL request could not be encoded.")
        })?;
        let request = invoker.invoke(IosDeviceOpenUrl::SERVICE, Some(IosDeviceOpenUrl::FEATURE), None, &input);
        self.call(IosDeviceCallKind::Change, request).await?;
        Ok(())
    }

    // Plumbing

    async fn will_terminate(&self, application_id: &str) {
        (self.options.policy.will_terminate)(application_id.to_owned()).await;
    }

    /// A yes about one application does not cover another.
    async fn confirm(&self, effect: ConfirmableEffect, application_id: &str, summary: String) -> TrailResult<()> {
        (self.options.policy.confirm)(ConfirmationRequest::new(effect, summary).about(application_id)).await
    }

    async fn read_artifact(&self, path: &Path) -> TrailResult<IosDeviceArtifactInfo> {
        let read = Arc::clone(&self.options.read_artifact);
        let path = path.to_path_buf();
        tokio::task::spawn_blocking(move || read(&path)).await.map_err(|error| {
            LOG.debug("artifact reading task failed", &[("error", LogValue::error(&error))]);
            TrailError::new(TrailErrorCode::Internal, "The artifact could not be read.")
        })?
    }

    async fn remove_application(&self, application_id: &str) -> TrailResult<()> {
        self.call(IosDeviceCallKind::Change, self.services.uninstall_app(application_id)).await?;
        // The device answers neither success nor failure: the list is the confirmation.
        let remaining = self.call(IosDeviceCallKind::Read, self.services.installed_apps(true)).await?;
        if remaining.iter().any(|app| app.bundle_identifier == application_id) {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                format!("The device did not remove {application_id}."),
            )
            .detail("applicationId", application_id));
        }
        Ok(())
    }

    async fn artifact_is_intact(&self, entry: &IosDeviceInstalledArtifactEntry) -> bool {
        if !entry.url.exists() {
            return false;
        }
        let Some(expected) = &entry.sha256 else { return true };
        // A rebuilt `.ipa` at the same path is another build: the reset would not restore what was
        // tested.
        match self.read_artifact(&entry.url).await {
            Ok(info) => info.sha256.as_ref() == Some(expected),
            Err(error) => {
                LOG.debug(
                    "physical device remembered artifact unreadable",
                    &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                );
                false
            }
        }
    }

    async fn require_under_test(&self, application_id: &str, operation: &str) -> TrailResult<()> {
        if self.options.book.contains(application_id)
            || (self.options.policy.is_under_test)(application_id.to_owned()).await
        {
            return Ok(());
        }
        Err(TrailError::new(
            TrailErrorCode::Forbidden,
            format!(
                "Trail only changes the app under test on a physical iPhone, and {application_id} is not it. Select \
                 it as the application first."
            ),
        )
        .detail("reason", "outside_app_under_test")
        .detail("operation", operation)
        .detail("applicationId", application_id))
    }

    async fn bundle_path(&self, application_id: &str) -> TrailResult<Option<String>> {
        let apps = self.call(IosDeviceCallKind::Read, self.services.installed_apps(true)).await?;
        Ok(apps.into_iter().find(|app| app.bundle_identifier == application_id).map(|app| app.path))
    }

    /// The pids of the processes running from the app bundle at `path`.
    async fn processes(&self, path: &str) -> TrailResult<Vec<u32>> {
        let all = self.call(IosDeviceCallKind::Read, self.services.running_processes()).await?;
        Ok(all
            .into_iter()
            .filter(|process| IosDeviceApplicationMapper::is_process(process.executable.as_deref(), path))
            .map(|process| process.pid)
            .collect())
    }

    /// After a device refusal of an operation on `application_id`: says it is not installed when it
    /// is not, and keeps `error` otherwise.
    async fn explain_refusal(&self, error: TrailError, application_id: &str) -> TrailError {
        if error.code != TrailErrorCode::CapabilityUnavailable {
            return error;
        }
        match self.services.installed_apps(true).await {
            Ok(apps) if !apps.iter().any(|app| app.bundle_identifier == application_id) => {
                not_installed(application_id)
            }
            Ok(_) => error,
            Err(failure) => {
                LOG.debug(
                    "physical device app list failed while explaining a refusal",
                    &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&failure))],
                );
                error
            }
        }
    }

    fn record_success(&self) {
        if let Some(slow_link) = &self.options.slow_link {
            slow_link.record_success();
        }
    }

    /// Runs a device call and tells its failure as a `TrailError`.
    async fn call<T>(
        &self,
        kind: IosDeviceCallKind,
        request: impl Future<Output = Result<T, IosDeviceServiceFailure>>,
    ) -> TrailResult<T> {
        match request.await {
            Ok(value) => {
                self.record_success();
                Ok(value)
            }
            Err(failure) => {
                LOG.debug(
                    "physical device application call failed",
                    &[
                        ("device", LogValue::id(&self.udid)),
                        ("kind", LogValue::private(format!("{kind:?}"))),
                        ("error", LogValue::error(&failure)),
                    ],
                );
                Err(IosDeviceFailureContainment::trail_error(
                    &failure,
                    kind,
                    &self.device_id,
                    (self.options.generation_alive)(),
                    IosDeviceFailureContext::Other,
                    PhysicalDeviceDiagnostic::OsVersionUnsupported,
                    &[],
                    self.options.slow_link.as_deref(),
                ))
            }
        }
    }
}

/// An app the device describes but the Home Screen list leaves out.
fn unlisted_application(application_id: &str, details: &IosDeviceAppDetails) -> TrailResult<InstalledApplication> {
    InstalledApplication::new(
        application_id,
        details.name.clone().unwrap_or_else(|| application_id.to_owned()),
        details.application_type.as_deref() == Some("System"),
        details.path.clone(),
        details.version.clone(),
        details.bundle_version.clone(),
    )
}
