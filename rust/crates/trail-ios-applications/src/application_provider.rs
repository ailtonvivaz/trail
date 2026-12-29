//! The applications of one iOS Simulator, through `simctl` and the device's host folders.

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use plist::{Dictionary, Value};
use trail_application::{ApplicationIcon, ApplicationIconCache, ApplicationLaunchOptions, InstalledApplication};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SimulatorAction;
use trail_ios_profile::{SimulatorAppFeatureInference, SimulatorFeatureGate};
use trail_ios_toolchain::{
    LOG, SharedCommandExecutor, SimulatorCommand, SimulatorCommandResult, default_ios_simulator_device_set,
};
use trail_logging::LogValue;

use crate::application_artifact::{self as artifact, ExtractionDirectory, Kind};
use crate::application_icon;
use crate::property_list::{parse, parse_dictionary, string};

mod notifications;

const COMMAND_TIMEOUT: Duration = Duration::from_secs(30);
pub(crate) const INSTALL_TIMEOUT: Duration = Duration::from_secs(180);
const COMMAND_OUTPUT_LIMIT_BYTES: usize = 1_024 * 1_024;
const INVENTORY_OUTPUT_LIMIT_BYTES: usize = 16 * 1_024 * 1_024;
const ICON_STATE_LIMIT_BYTES: usize = 4 * 1_024 * 1_024;
const HOME_SCREEN_VALUE_LIMIT: usize = 100_000;

pub struct IosSimulatorApplicationProvider {
    pub(crate) device_id: DeviceId,
    xcrun_path: String,
    pub(crate) command_executor: SharedCommandExecutor,
    /// The device set folder, CoreSimulator's default one.
    pub(crate) device_set: PathBuf,
    icon_cache: Arc<Mutex<ApplicationIconCache>>,
    feature_gate: Option<Arc<SimulatorFeatureGate>>,
}

impl IosSimulatorApplicationProvider {
    pub fn new(
        device_id: DeviceId,
        xcrun_path: impl Into<String>,
        command_executor: SharedCommandExecutor,
        feature_gate: Option<Arc<SimulatorFeatureGate>>,
    ) -> Self {
        Self {
            device_id,
            xcrun_path: xcrun_path.into(),
            command_executor,
            device_set: default_ios_simulator_device_set(),
            icon_cache: Arc::default(),
            feature_gate,
        }
    }

    pub(crate) fn udid(&self) -> &str {
        self.device_id.native_identifier()
    }

    fn icon_cache(&self) -> MutexGuard<'_, ApplicationIconCache> {
        self.icon_cache.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Every user app, and the system apps the home screen shows (as on Android, only apps with
    /// a launcher entry): extensions, posters, CarPlay and system services stay out. When the
    /// home screen cannot be read, every system app is listed.
    pub async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        let records = self.installed_application_records().await?;
        let home_screen = self.home_screen_application_ids();
        let mut applications = Vec::new();
        for (application_id, value) in &records {
            let Some(info) = value.as_dictionary() else { continue };
            let application = installed_application(application_id, info)?;
            let hidden = application.is_system
                && home_screen.as_ref().is_some_and(|home_screen| !home_screen.contains(application_id));
            if !hidden {
                applications.push(application);
            }
        }
        Ok(applications)
    }

    /// Every installed record, the system apps the list leaves out too.
    pub async fn is_application_installed(&self, application_id: &str) -> TrailResult<bool> {
        let records = self.installed_application_records().await?;
        Ok(records.get(application_id).is_some_and(|record| record.as_dictionary().is_some()))
    }

    /// The bundle ids SpringBoard keeps on the home screen and in the dock, from the device's
    /// `IconState.plist`; `None` when the file is missing or unreadable (logged).
    fn home_screen_application_ids(&self) -> Option<HashSet<String>> {
        let path = self.device_set.join(self.udid()).join("data/Library/SpringBoard/IconState.plist");
        let data = match fs::read(path) {
            Ok(data) => data,
            Err(error) => {
                LOG.debug("Home screen unreadable, listing every system app", &[("cause", LogValue::error(&error))]);
                return None;
            }
        };
        if data.len() > ICON_STATE_LIMIT_BYTES {
            LOG.debug("IconState.plist too large", &[("bytes", LogValue::public(data.len()))]);
            return None;
        }
        let Some(icon_state) = parse(&data) else {
            LOG.debug("Home screen unreadable, listing every system app", &[]);
            return None;
        };
        let ids = home_screen_application_ids(&icon_state);
        (!ids.is_empty()).then_some(ids)
    }

    pub async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        let mut records = self.installed_application_records().await?;
        let Some(info) = records.remove(application_id).and_then(Value::into_dictionary) else {
            return ApplicationIcon::unavailable(
                application_id,
                trail_application::ApplicationIconUnavailableReason::ApplicationNotInstalled,
            );
        };
        let device_id = self.device_id.clone();
        let cache = Arc::clone(&self.icon_cache);
        let application_id = application_id.to_owned();
        blocking(move || application_icon::resolve(&device_id, &cache, &application_id, &info)).await
    }

    /// Installs a simulator `.app`, or the `.app` inside an `.ipa`. A device-only build is
    /// rejected before simctl, whose own failure for it does not say why.
    /// Returns the installed app's bundle identifier, read from the `.app` that was installed.
    pub async fn install_application(&self, artifact_path: &Path) -> TrailResult<Option<String>> {
        match artifact::kind(artifact_path)? {
            Kind::ApplicationBundle => self.install_bundle(artifact_path).await,
            Kind::Archive => {
                let extraction = ExtractionDirectory::make()?;
                let command = SimulatorCommand::new(
                    "/usr/bin/ditto",
                    [
                        "-x".to_owned(),
                        "-k".to_owned(),
                        artifact_path.display().to_string(),
                        extraction.path().display().to_string(),
                    ],
                )
                .output_limit_bytes(64 * 1_024);
                let result = self.command_executor.run(command, INSTALL_TIMEOUT).await?;
                if !result.termination.succeeded() {
                    return Err(artifact::unreadable_archive(artifact_path, native_error(&result)));
                }
                let application = artifact::payload_application(extraction.path(), artifact_path)?;
                self.install_bundle(&application).await
            }
        }
    }

    async fn install_bundle(&self, bundle: &Path) -> TrailResult<Option<String>> {
        artifact::validate_simulator_bundle(bundle)?;
        // Read before simctl: an .ipa's extraction is gone once the install returns.
        let application_id = artifact::bundle_identifier(bundle);
        let path = bundle.display().to_string();
        self.simctl_within(&["install", self.udid(), &path], INSTALL_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await?;
        // Read while the bundle is still on disk: an .ipa's extraction is removed right after.
        self.notice_features_the_app_declares(bundle, application_id.as_deref()).await;
        Ok(application_id)
    }

    /// Best effort, and never in the way of an install: a guess about an app cannot be a reason
    /// to fail installing it.
    async fn notice_features_the_app_declares(&self, bundle: &Path, application_id: Option<&str>) {
        let (Some(feature_gate), Some(application_id)) = (&self.feature_gate, application_id) else { return };
        let evidence = SimulatorAppFeatureInference::new(Arc::clone(&self.command_executor)).inspect(bundle).await;
        feature_gate.raise_application_notices(&evidence, application_id, self.udid()).await;
    }

    pub async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.simctl(&["uninstall", self.udid(), application_id]).await?;
        self.icon_cache().invalidate(&self.device_id, application_id);
        Ok(())
    }

    pub async fn launch_application(&self, application_id: &str, options: ApplicationLaunchOptions) -> TrailResult<()> {
        if options.relaunch {
            self.terminate_application(application_id).await?;
        }
        let mut arguments = vec!["launch", self.udid(), application_id];
        arguments.extend(options.arguments.iter().map(String::as_str));
        self.simctl(&arguments).await?;
        Ok(())
    }

    /// Brings a running application forward without relaunching it. The guest's launchd is the
    /// truth for "runs": an app's `UIKitApplication:<id>[…]` job exists only while its process
    /// does. `simctl launch` of a running app only foregrounds it — measured on iOS 27.2, the pid
    /// stays and it takes ~0.3s, against ~0.5s for the launchd read.
    pub async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        let jobs = self.simctl(&["spawn", self.udid(), "launchctl", "list"]).await?;
        if !is_running(application_id, &jobs.standard_output) {
            let installed = self.installed_application_records().await?.contains_key(application_id);
            let (code, message) = if installed {
                (
                    TrailErrorCode::ApplicationNotRunning,
                    "The application is not running; launch it before activating it.",
                )
            } else {
                (TrailErrorCode::ApplicationNotInstalled, "The application is not installed.")
            };
            return Err(TrailError::new(code, message).detail("applicationId", application_id));
        }
        self.simctl(&["launch", self.udid(), application_id]).await?;
        Ok(())
    }

    pub async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        match self.simctl(&["terminate", self.udid(), application_id]).await {
            Ok(_) => Ok(()),
            Err(error) => {
                let native = error
                    .details
                    .iter()
                    .find(|detail| detail.key == "nativeError")
                    .map(|detail| detail.value.to_lowercase())
                    .unwrap_or_default();
                if ["not currently running", "found nothing to terminate"].iter().any(|text| native.contains(text)) {
                    Ok(())
                } else {
                    Err(error)
                }
            }
        }
    }

    pub async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.clear_application_data(application_id).await?;
        self.launch_application(application_id, ApplicationLaunchOptions::default()).await
    }

    /// A custom scheme always reaches its app. An `https` link is only a universal link while
    /// `swcd` runs; without it the guest just opens Safari, which looks like the app ignoring
    /// its own link — so that one is refused and explained instead.
    pub async fn open_url(&self, url: &str) -> TrailResult<()> {
        if let Some(feature_gate) = &self.feature_gate
            && is_web_link(url)
        {
            feature_gate.require_features(&SimulatorAction::open_universal_link(), self.udid()).await?;
        }
        self.simctl(&["openurl", self.udid(), url]).await?;
        Ok(())
    }

    pub(crate) async fn simctl(&self, arguments: &[&str]) -> TrailResult<SimulatorCommandResult> {
        self.simctl_within(arguments, COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await
    }

    async fn simctl_within(
        &self,
        arguments: &[&str],
        timeout: Duration,
        output_limit_bytes: usize,
    ) -> TrailResult<SimulatorCommandResult> {
        let command =
            SimulatorCommand::new(self.xcrun_path.clone(), std::iter::once("simctl").chain(arguments.iter().copied()))
                .output_limit_bytes(output_limit_bytes);
        let result = self.command_executor.run(command, timeout).await?;
        if !result.termination.succeeded() {
            let native_error = native_error(&result);
            return Err(TrailError::new(error_code(native_error), "The iOS Simulator application operation failed.")
                .retryable(false)
                .detail("operation", arguments.first().copied().unwrap_or("simctl"))
                .detail("nativeError", native_error.chars().take(4_096).collect::<String>()));
        }
        Ok(result)
    }

    pub(crate) async fn installed_application_records(&self) -> TrailResult<Dictionary> {
        let result =
            self.simctl_within(&["listapps", self.udid()], COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;
        parse_dictionary(result.standard_output.as_bytes()).ok_or_else(|| {
            TrailError::new(TrailErrorCode::ProtocolMismatch, "simctl listapps returned an invalid property list.")
        })
    }
}

/// Runs file system work off the async workers.
pub(crate) async fn blocking<T: Send + 'static>(
    work: impl FnOnce() -> TrailResult<T> + Send + 'static,
) -> TrailResult<T> {
    tokio::task::spawn_blocking(work)
        .await
        .map_err(|error| TrailError::new(TrailErrorCode::Internal, error.to_string()))?
}

fn native_error(result: &SimulatorCommandResult) -> &str {
    if result.standard_error.is_empty() { &result.standard_output } else { &result.standard_error }
}

fn error_code(native_error: &str) -> TrailErrorCode {
    let native_error = native_error.to_lowercase();
    if ["not installed", "no such application", "does not exist"].iter().any(|text| native_error.contains(text)) {
        TrailErrorCode::ApplicationNotInstalled
    } else {
        TrailErrorCode::CapabilityUnavailable
    }
}

pub(crate) fn installed_application(application_id: &str, info: &Dictionary) -> TrailResult<InstalledApplication> {
    let name = string(info, "CFBundleDisplayName").or_else(|| string(info, "CFBundleName")).unwrap_or(application_id);
    InstalledApplication::new(
        application_id,
        name,
        string(info, "ApplicationType") != Some("User"),
        string(info, "Path").map(str::to_owned),
        string(info, "CFBundleShortVersionString").map(str::to_owned),
        string(info, "CFBundleVersion").map(str::to_owned),
    )
}

/// Every string of the icon state (pages, dock, folders, widget stacks). Widgets name their
/// extension (`com.apple.mobilecal.CalendarWidgetExtension`), never a system app on their own.
pub(crate) fn home_screen_application_ids(icon_state: &Value) -> HashSet<String> {
    let mut ids = HashSet::new();
    let mut pending = vec![icon_state];
    let mut visited = 0;
    while visited < HOME_SCREEN_VALUE_LIMIT
        && let Some(value) = pending.pop()
    {
        visited += 1;
        match value {
            Value::String(id) => {
                ids.insert(id.clone());
            }
            Value::Array(values) => pending.extend(values),
            Value::Dictionary(values) => pending.extend(values.values()),
            _ => {}
        }
    }
    ids
}

/// Whether `launchctl list` (pid, status, label per line) holds a live job of the app.
pub(crate) fn is_running(application_id: &str, launchd_jobs: &str) -> bool {
    let label = format!("UIKitApplication:{application_id}[");
    launchd_jobs.split('\n').any(|line| {
        let columns: Vec<&str> = line.splitn(3, '\t').filter(|column| !column.is_empty()).collect();
        columns.len() == 3 && columns[0].parse::<i64>().is_ok() && columns[2].starts_with(&label)
    })
}

pub(crate) fn is_web_link(url: &str) -> bool {
    url.split_once(':')
        .is_some_and(|(scheme, _)| scheme.eq_ignore_ascii_case("http") || scheme.eq_ignore_ascii_case("https"))
}
