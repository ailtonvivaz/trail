//! The applications of one Android device: inventory, icons, install, lifecycle, details, export
//! and deep links, all through `adb`.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use jiff::tz::TimeZone;
use regex::Regex;
use serde::Deserialize;
use trail_application::{
    ApplicationBuildType, ApplicationDetails, ApplicationExportDestination, ApplicationIcon, ApplicationIconCache,
    ApplicationIconCacheKey, ApplicationIconLimits, ApplicationIconUnavailableReason, ApplicationLaunchOptions,
    InstalledApplication,
};
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::apk_package_identifier::AndroidAPKPackageIdentifier;
use crate::binary_manifest::{AndroidBinaryManifest, AndroidBinaryManifestFacts};
use crate::command::{
    AndroidCommand, CommandErrorKind, CommandResult, CommandRunner, CommandTermination, SharedCommandRunner,
};
use crate::dev_server_reverse::{self, AndroidDevServerReverseLedger};
use crate::device_user::{AndroidDeviceUser, AndroidDeviceUserResolver};
use crate::log::{APPLICATIONS as LOG, private};
use crate::screenshot_command::{
    AndroidScreenshotCommand, AndroidScreenshotCommandExecuting, AndroidScreenshotCommandExecutionError,
    AndroidSubprocessScreenshotCommandExecutor,
};
use crate::shell_command::{AndroidShell, AndroidShellCommand, AndroidShellWord};

mod notifications;

const COMMAND_TIMEOUT: Duration = Duration::from_secs(30);
const INSTALL_TIMEOUT: Duration = Duration::from_secs(180);
const COMMAND_OUTPUT_LIMIT_BYTES: usize = 1_024 * 1_024;
const INVENTORY_OUTPUT_LIMIT_BYTES: usize = 16 * 1_024 * 1_024;
const NATIVE_ERROR_LIMIT: usize = 4_096;
const RUNNER_APPLICATION_ID: &str = "app.vivaz.trail.runner";
const ICON_METADATA_OUTPUT_LIMIT_BYTES: usize = 64 * 1_024;
const ICON_DIAGNOSTIC_LIMIT_BYTES: usize = 256 * 1_024;
const ICON_AUTHORITY: &str = "app.vivaz.trail.runner.metadata";
const LABELS_OUTPUT_LIMIT_BYTES: usize = 4 * 1_024 * 1_024;
const MANIFEST_OUTPUT_LIMIT_BYTES: usize = 4 * 1_024 * 1_024;
const MANIFEST_CACHE_LIMIT: usize = 64;

/// `versionName` and `versionCode` of one application, when the dump says them.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidApplicationVersion {
    pub version: Option<String>,
    pub build: Option<String>,
}

pub struct AndroidApplicationProvider {
    adb_path: PathBuf,
    serial: String,
    /// The Session's device, which keys the icon cache. Without one (tests) the serial names an
    /// emulator.
    device_id: Option<DeviceId>,
    runner: SharedCommandRunner,
    icon_executor: Arc<dyn AndroidScreenshotCommandExecuting>,
    icon_cache: Mutex<ApplicationIconCache>,
    /// The base APK's manifest facts by path. An update installs to a new `/data/app/~~…` folder,
    /// so a path never names two builds; the Apps tab reads details twice per open.
    manifest_cache: Mutex<HashMap<String, AndroidBinaryManifestFacts>>,
    /// The device's current user, asked once (lazily) for this Session: every package and activity
    /// command names it, so a second user the shell may not cross into (Secure Folder, a work
    /// profile) cannot fail them.
    user_resolver: AndroidDeviceUserResolver,
    /// A physical phone gets no curated `adb reverse` set with its Session: launching a debuggable
    /// app, or opening a dev client by URL, reverses only the dev-server port that app uses.
    reverses_application_dev_server: bool,
}

impl AndroidApplicationProvider {
    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        device_id: Option<DeviceId>,
        runner: SharedCommandRunner,
    ) -> Self {
        Self {
            adb_path: adb_path.into(),
            serial: serial.into(),
            device_id,
            runner,
            icon_executor: Arc::new(AndroidSubprocessScreenshotCommandExecutor),
            icon_cache: Mutex::default(),
            manifest_cache: Mutex::default(),
            user_resolver: AndroidDeviceUserResolver::new(),
            reverses_application_dev_server: false,
        }
    }

    #[must_use]
    pub fn with_icon_command_executor(mut self, executor: Arc<dyn AndroidScreenshotCommandExecuting>) -> Self {
        self.icon_executor = executor;
        self
    }

    #[must_use]
    pub fn reversing_application_dev_server(mut self, reverses: bool) -> Self {
        self.reverses_application_dev_server = reverses;
        self
    }

    /// Before the app starts, so its dev client finds Metro on the first try: the port the app
    /// names, or on a phone React Native's default `localhost:8081` (a fresh install names none).
    /// Any debuggable app may get here (the Runner, a native sample); `reverse_if_metro` opens the
    /// port only when Metro itself answers there, never another service of the computer.
    async fn reverse_application_dev_server(&self, application_id: &str) {
        if !self.reverses_application_dev_server {
            return;
        }
        let user = self.current_user().await;
        let physical =
            self.device_id.as_ref().is_some_and(|device_id| device_id.namespace() == DeviceNamespace::AndroidDevice);
        let Some(server) = dev_server_reverse::application_dev_server(
            application_id,
            &self.adb_path,
            &self.serial,
            &self.runner,
            user,
        )
        .await
        .dev_server(physical) else {
            return;
        };
        self.reverse_if_metro(&server).await;
    }

    async fn reverse_if_metro(&self, server: &dev_server_reverse::ApplicationDevServer) {
        dev_server_reverse::reverse_if_metro(
            server,
            &self.adb_path,
            &self.serial,
            &self.runner,
            &AndroidDevServerReverseLedger::shared(),
            &dev_server_reverse::metro_probe(),
        )
        .await;
    }

    /// Whether an app of this device may be talking to Metro through a rule Trail created.
    pub fn has_dev_server_reverses(&self) -> bool {
        !AndroidDevServerReverseLedger::shared().ports(&self.serial).is_empty()
    }

    /// At the Session's end: removes the `adb reverse` rules Trail created for this device's dev
    /// server (never one that was there before). Best effort, logged in debug.
    pub async fn release_dev_server_reverses(&self) {
        dev_server_reverse::release(
            &self.adb_path,
            &self.serial,
            &self.runner,
            &AndroidDevServerReverseLedger::shared(),
        )
        .await;
    }

    async fn current_user(&self) -> AndroidDeviceUser {
        self.user_resolver.current(&self.adb_path, &self.serial, &self.runner).await
    }

    fn cache_device_id(&self) -> TrailResult<DeviceId> {
        match &self.device_id {
            Some(device_id) => Ok(device_id.clone()),
            None => DeviceId::new(DeviceNamespace::AndroidEmulator, self.serial.clone()),
        }
    }

    fn icon_cache(&self) -> MutexGuard<'_, ApplicationIconCache> {
        self.icon_cache.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn list_installed_applications(&self) -> TrailResult<Vec<InstalledApplication>> {
        let user = self.current_user().await;
        let mut query = literals(["cmd", "package", "query-activities"]);
        query.extend(user.words());
        query.extend(literals([
            "--components",
            "-a",
            "android.intent.action.MAIN",
            "-c",
            "android.intent.category.LAUNCHER",
        ]));
        let launchable_result =
            self.successful_adb(shell(query), "list", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;
        let mut third = literals(["pm", "list", "packages"]);
        third.extend(user.words());
        third.extend(literals(["-3"]));
        let third_party_result =
            self.successful_adb(shell(third), "list", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;

        let launchable = AndroidApplicationParser::launchable_application_ids(&launchable_result.standard_output)?;
        let third_party = AndroidApplicationParser::third_party_application_ids(&third_party_result.standard_output)?;

        let labels = self.application_labels().await;
        let mut listed: Vec<String> = launchable.into_iter().filter(|id| !is_private_runner_application(id)).collect();
        listed.sort();
        let user_apps: Vec<&String> = listed.iter().filter(|id| third_party.contains(*id)).collect();
        let versions = self.application_versions(&user_apps).await?;
        listed
            .iter()
            .map(|application_id| {
                let version = versions.get(application_id).cloned().unwrap_or_default();
                InstalledApplication::new(
                    application_id.clone(),
                    labels.get(application_id).unwrap_or(application_id).clone(),
                    !third_party.contains(application_id),
                    None,
                    version.version,
                    version.build,
                )
            })
            .collect()
    }

    /// `versionName` and `versionCode` of the user's apps, in one `dumpsys package` call per app
    /// inside one shell (the ids were validated by the package parser). `grep -m2` closes the pipe
    /// early and dumpsys then prints "Failed to write … Broken pipe", which reads as a native
    /// failure: its stderr is dropped. Best effort: without it the list still works without
    /// versions, so every failure but cancellation is logged.
    async fn application_versions(
        &self,
        application_ids: &[&String],
    ) -> TrailResult<HashMap<String, AndroidApplicationVersion>> {
        if application_ids.is_empty() {
            return Ok(HashMap::new());
        }
        let ids: Vec<String> = application_ids.iter().map(|id| AndroidShell::quote_unless_plain(id)).collect();
        let script = format!(
            "for p in {}; do echo \"PKG $p\";{}",
            ids.join(" "),
            " dumpsys package $p 2>/dev/null | grep -E -m2 \"versionCode=|versionName=\"; done"
        );
        let result = self
            .successful_adb(vec!["shell".to_owned(), script], "list", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES)
            .await;
        match result {
            Ok(result) => Ok(AndroidApplicationParser::application_versions(&result.standard_output)),
            Err(error) if error.code == TrailErrorCode::Cancelled => Err(error),
            Err(error) => {
                debug_log("android_application_versions_unavailable", "*", &error.to_string());
                Ok(HashMap::new())
            }
        }
    }

    /// The launcher name of each application, read from the Runner's metadata provider (the
    /// device's `PackageManager`, as the launcher shows it). Best effort: without it the list still
    /// works and names an application by its package, so every failure is logged and yields no
    /// labels.
    async fn application_labels(&self) -> HashMap<String, String> {
        let user = self.current_user().await;
        let command = self.content_read(
            &user,
            &format!("content://{ICON_AUTHORITY}/application-labels"),
            LABELS_OUTPUT_LIMIT_BYTES,
        );
        let result = match self.icon_executor.run(command, COMMAND_TIMEOUT).await {
            Ok(result) => result,
            Err(error) => {
                debug_log("android_application_labels_unavailable", "*", &error.to_string());
                return HashMap::new();
            }
        };
        if !result.termination.succeeded() || result.standard_output_truncated {
            let diagnostic = diagnostic_of(&result.standard_error, &result.standard_output);
            debug_log("android_application_labels_unavailable", "*", &diagnostic);
            return HashMap::new();
        }
        match AndroidApplicationParser::application_labels(&result.standard_output) {
            Ok(labels) => labels,
            Err(_) => {
                debug_log("android_application_labels_malformed", "*", &diagnostic_of(&[], &result.standard_output));
                HashMap::new()
            }
        }
    }

    fn content_read(&self, user: &AndroidDeviceUser, uri: &str, limit: usize) -> AndroidScreenshotCommand {
        let mut arguments: Vec<String> =
            ["-s", &self.serial, "exec-out", "content", "read"].map(str::to_owned).to_vec();
        arguments.extend(user.arguments());
        arguments.extend(["--uri".to_owned(), uri.to_owned()]);
        AndroidScreenshotCommand::new(self.adb_path.clone(), arguments, limit, ICON_DIAGNOSTIC_LIMIT_BYTES)
    }

    /// Returns the installed package identifier, read from the APK's own manifest on the host
    /// ([`AndroidAPKPackageIdentifier`]; no build-tools needed) so `app install --launch` knows
    /// what to launch. An APK whose manifest cannot be read still installs; the receipt then
    /// carries no identifier and the debug log says why.
    pub async fn install_application(&self, bundle: &Path) -> TrailResult<Option<String>> {
        let is_apk = bundle.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("apk"));
        let bundle_path = bundle.to_string_lossy().into_owned();
        if !is_apk || !bundle.is_file() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The APK does not exist or is not a regular file.",
            )
            .detail("bundlePath", bundle_path));
        }

        let application_id = read_package_identifier(bundle).await;
        let user = self.current_user().await;
        let mut arguments = vec!["install".to_owned()];
        arguments.extend(user.arguments());
        arguments.extend(["-r".to_owned(), bundle_path]);
        let outcome = async {
            let result = self.successful_adb(arguments, "install", INSTALL_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await?;
            require_confirmed_success(&result, "install")
        }
        .await;
        match outcome {
            Ok(()) => {
                // A cold boot after an unresponsive Emulator stops has only the guest disk.
                // Flush package writes before the caller can launch the newly installed app.
                if self.device_id.as_ref().is_some_and(|id| id.namespace() == DeviceNamespace::AndroidEmulator) {
                    let sync = vec!["shell".to_owned(), "sync".to_owned()];
                    if let Err(error) = self
                        .successful_adb(sync, "install-sync", Duration::from_secs(5), COMMAND_OUTPUT_LIMIT_BYTES)
                        .await
                    {
                        // The package manager already confirmed the install. Do not invite a retry.
                        LOG.debug("android_emulator_install_sync_failed", &[("error", LogValue::error(&error))]);
                    }
                }
                Ok(application_id)
            }
            // The package named in the APK is the one the remediation is about.
            Err(error) => Err(match application_id {
                Some(id) if error.details.iter().any(|detail| detail.key == "adbCode") => {
                    error.detail("applicationId", id)
                }
                _ => error,
            }),
        }
    }

    pub async fn application_icon(&self, application_id: &str) -> TrailResult<ApplicationIcon> {
        if !AndroidApplicationParser::is_valid_application_id(application_id) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Android application icon lookup requires a valid package identifier.",
            )
            .detail("applicationId", application_id));
        }
        let unavailable = |reason| ApplicationIcon::unavailable(application_id, reason);
        if let Err(error) = self.require_installed(application_id, "application_icon").await {
            if error.code != TrailErrorCode::ApplicationNotInstalled {
                return Err(error);
            }
            debug_log("android_application_icon_application_missing", application_id, error.code.as_str());
            return unavailable(ApplicationIconUnavailableReason::ApplicationNotInstalled);
        }

        let uri = format!("content://{ICON_AUTHORITY}/application-icons/{application_id}");
        let user = self.current_user().await;
        let mut query = literals(["content", "query"]);
        query.extend(user.words());
        query.extend([AndroidShellWord::from("--uri"), AndroidShellWord::value(uri.as_str())]);
        let metadata = self
            .successful_adb(
                shell(query),
                "application_icon_metadata",
                COMMAND_TIMEOUT,
                ICON_METADATA_OUTPUT_LIMIT_BYTES,
            )
            .await?;
        let Some(source_revision) = AndroidApplicationParser::icon_source_revision(&metadata.standard_output)? else {
            return unavailable(ApplicationIconUnavailableReason::ProviderUnavailable);
        };
        let cache_key = ApplicationIconCacheKey::new(self.cache_device_id()?, application_id, source_revision)?;
        if let Some(cached) = self.icon_cache().value(&cache_key).cloned() {
            return Ok(cached);
        }

        let command = self.content_read(&user, &uri, ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES);
        let result = match self.icon_executor.run(command, COMMAND_TIMEOUT).await {
            Ok(result) => result,
            Err(error) => {
                use AndroidScreenshotCommandExecutionError as Failure;
                return match error {
                    Failure::OutputLimitExceeded => unavailable(ApplicationIconUnavailableReason::PayloadTooLarge),
                    Failure::TimedOut => {
                        Err(TrailError::new(TrailErrorCode::Timeout, "Android application icon extraction timed out.")
                            .retryable(true)
                            .detail("applicationId", application_id))
                    }
                    Failure::SubprocessFailed => Err(TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The ADB application icon command could not be executed.",
                    )
                    .retryable(true)
                    .detail("applicationId", application_id)),
                    Failure::InvalidOutputLimit => Err(TrailError::new(
                        TrailErrorCode::Internal,
                        "Android application icon extraction has an invalid output bound.",
                    )),
                };
            }
        };
        if result.standard_output_truncated
            || result.standard_output.len() > ApplicationIconLimits::MAXIMUM_PAYLOAD_BYTES
        {
            return unavailable(ApplicationIconUnavailableReason::PayloadTooLarge);
        }
        if result.standard_error_truncated || result.standard_error.len() > ICON_DIAGNOSTIC_LIMIT_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Android application icon diagnostics exceeded their bounded capture.",
            )
            .retryable(true));
        }
        if !result.termination.succeeded() {
            let diagnostic = diagnostic_of(&result.standard_error, &result.standard_output);
            if is_adb_transport_failure(&diagnostic) {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The ADB transport became unavailable during icon extraction.",
                )
                .retryable(true)
                .detail("applicationId", application_id)
                .detail("nativeError", diagnostic));
            }
            debug_log("android_application_icon_provider_unavailable", application_id, &diagnostic);
            return unavailable(ApplicationIconUnavailableReason::ProviderUnavailable);
        }
        if result.standard_output.is_empty() {
            return unavailable(ApplicationIconUnavailableReason::IconAssetMissing);
        }
        let Some(media_type @ "image/png") = ApplicationIcon::detected_media_type(&result.standard_output) else {
            return unavailable(ApplicationIconUnavailableReason::InvalidImage);
        };
        let icon = ApplicationIcon::new(application_id, media_type, result.standard_output)?;
        self.icon_cache().insert(icon.clone(), cache_key)?;
        Ok(icon)
    }

    pub async fn uninstall_application(&self, application_id: &str) -> TrailResult<()> {
        self.require_installed(application_id, "uninstall").await?;
        let user = self.current_user().await;
        let mut arguments = vec!["uninstall".to_owned()];
        arguments.extend(user.arguments());
        arguments.push(application_id.to_owned());
        let result = self.successful(arguments, "uninstall").await?;
        require_confirmed_success(&result, "uninstall")?;
        let device_id = self.cache_device_id()?;
        self.icon_cache().invalidate(&device_id, application_id);
        Ok(())
    }

    pub async fn launch_application(
        &self,
        application_id: &str,
        options: &ApplicationLaunchOptions,
    ) -> TrailResult<()> {
        if !options.arguments.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::InputUnsupported,
                "Trail cannot pass launch arguments to an Android application.",
            )
            .detail("field", "arguments"));
        }
        if options.relaunch {
            self.terminate(application_id, "launch").await?;
        }
        self.reverse_application_dev_server(application_id).await;
        self.launch(application_id, "launch").await
    }

    pub async fn activate_application(&self, application_id: &str) -> TrailResult<()> {
        let pidof = shell(vec![AndroidShellWord::from("pidof"), AndroidShellWord::value(application_id)]);
        let pid_result = self.execute_adb(pidof, "activate", COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await?;
        if let Err(error) = require_running_pid(&pid_result, application_id, "activate") {
            if error.code == TrailErrorCode::ApplicationNotRunning {
                // `pidof` uses the same empty/exit-one result for a stopped package and an absent
                // one. Preserve the fast path for a running app, then disambiguate only the
                // negative path.
                self.require_installed(application_id, "activate").await?;
            }
            return Err(error);
        }

        let mut dumpsys = literals(["dumpsys", "activity", "activities"]);
        dumpsys.push(AndroidShellWord::value(application_id));
        let tasks_result =
            self.successful_adb(shell(dumpsys), "activate", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;
        let Some(task_id) = AndroidApplicationParser::task_id(application_id, &tasks_result.standard_output)? else {
            // The process is alive but the activity manager's dump names no task for this exact
            // package (a relaunch can leave the task under another affinity, and the dump format
            // varies by release). The launcher intent is what the system itself uses to bring an
            // app forward: it resumes the existing task instead of starting a second one.
            debug_log("android_activate_task_not_in_dump", application_id, "falling back to the launcher intent");
            return self.launch(application_id, "activate").await;
        };

        let mut focus: Vec<String> = ["shell", "am", "task", "focus"].map(str::to_owned).to_vec();
        focus.push(task_id.to_string());
        self.successful(focus, "activate").await?;
        Ok(())
    }

    pub async fn terminate_application(&self, application_id: &str) -> TrailResult<()> {
        self.terminate(application_id, "terminate").await
    }

    pub async fn reset_application(&self, application_id: &str) -> TrailResult<()> {
        self.clear_data(application_id, "reset").await?;
        self.launch(application_id, "reset").await
    }

    /// Quits the app and erases its data (`pm clear`); it stays installed and closed.
    pub async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.clear_data(application_id, "clear_data").await
    }

    async fn clear_data(&self, application_id: &str, operation: &'static str) -> TrailResult<()> {
        self.terminate(application_id, operation).await?;
        let user = self.current_user().await;
        let mut words = literals(["pm", "clear"]);
        words.extend(user.words());
        words.push(AndroidShellWord::value(application_id));
        let result = self.successful(shell(words), operation).await?;
        require_confirmed_success(&result, operation)
    }

    /// One `dumpsys package` for the dates, minimum SDK and flags; APK sizes from `pm path`; the
    /// data size (on request) through `run-as`, which only a debuggable app allows.
    pub async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        self.require_installed(application_id, "info").await?;
        // The app's own block only (never the whole inventory): version, flags and dates come from
        // it, the name from the launcher labels.
        let mut words = literals(["dumpsys", "package"]);
        words.push(AndroidShellWord::value(application_id));
        let dump = self.successful_adb(shell(words), "info", COMMAND_TIMEOUT, INVENTORY_OUTPUT_LIMIT_BYTES).await?;
        let zone = self.device_time_zone().await;
        let package = AndroidApplicationParser::package_details(&dump.standard_output, &zone);
        let labels = self.application_labels().await;
        let application = InstalledApplication::new(
            application_id,
            labels.get(application_id).map_or(application_id, String::as_str),
            package.is_system,
            None,
            package.version_name.clone(),
            package.version_code.clone(),
        )?;
        let apks = self.apk_paths(application_id, "info").await?;
        let bundle_size = self.apk_size(&apks).await;
        // `dumpsys` prints neither `<profileable>` nor `compileSdkVersion`: the base APK's manifest
        // tells.
        let manifest = match apks.first() {
            Some(base) => self.manifest_facts(base).await,
            None => None,
        };
        let build_type = match package.debuggable {
            Some(true) => Some(ApplicationBuildType::Debug),
            Some(false) => manifest.map(|facts| {
                if facts.profileable_by_shell { ApplicationBuildType::Profile } else { ApplicationBuildType::Release }
            }),
            None => None,
        };
        let data_size = if include_data_size && package.debuggable == Some(true) {
            self.debuggable_data_size(application_id).await
        } else {
            None
        };
        let mut details = ApplicationDetails::new(application);
        details.push_unavailable_reason = self.push_unavailable_reason(application_id, &package).await;
        details.installed_at = package.first_install_time;
        details.updated_at = package.last_update_time;
        details.minimum_os_version = package.min_sdk;
        details.target_sdk_version = package.target_sdk;
        details.compile_sdk_version =
            manifest.and_then(|facts| facts.compile_sdk_version).map(|version| version.to_string());
        details.build_type = build_type;
        details.url_schemes = package.url_schemes;
        details.link_domains = package.link_domains;
        details.bundle_size_bytes = bundle_size;
        details.data_size_bytes = data_size;
        Ok(details.normalized())
    }

    /// Pulls the base APK and every split into `directory/<package>/`.
    pub async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        let installed = self.list_installed_applications().await?;
        if installed.iter().any(|app| app.application_id == application_id && app.is_system) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "System applications cannot be exported.")
                .detail("applicationId", application_id));
        }
        let apks = self.apk_paths(application_id, "export").await?;
        let folder = directory.join(application_id);
        let files: Vec<PathBuf> = apks.iter().map(|apk| folder.join(apk.rsplit('/').next().unwrap_or(apk))).collect();
        ApplicationExportDestination::prepare(&folder, &files)?;
        for (remote, local) in apks.iter().zip(&files) {
            let arguments = vec!["pull".to_owned(), remote.clone(), local.to_string_lossy().into_owned()];
            if let Err(error) =
                self.successful_adb(arguments, "export", INSTALL_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await
            {
                // Half the APKs would block every retry into the same folder.
                for file in files.iter().filter(|file| file.exists()) {
                    if let Err(removal) = std::fs::remove_file(file) {
                        debug_log(
                            "android_export_partial_left",
                            application_id,
                            &format!("{}: {removal}", file.display()),
                        );
                    }
                }
                return Err(error);
            }
        }
        Ok(files)
    }

    async fn apk_paths(&self, application_id: &str, operation: &'static str) -> TrailResult<Vec<String>> {
        let user = self.current_user().await;
        let result = self.successful(pm_path(&user, application_id), operation).await?;
        let paths = AndroidApplicationParser::apk_paths(&result.standard_output);
        if paths.is_empty() {
            return Err(TrailError::new(TrailErrorCode::ApplicationNotInstalled, "The application is not installed.")
                .detail("applicationId", application_id));
        }
        Ok(paths)
    }

    /// Best effort: a missing size leaves the field empty, logged.
    async fn apk_size(&self, apks: &[String]) -> Option<i64> {
        let mut words = literals(["stat", "-c", "%s"]);
        words.extend(apks.iter().map(|apk| AndroidShellWord::value(apk.as_str())));
        match self.successful(shell(words), "info").await {
            Ok(result) => {
                let sizes: Vec<i64> =
                    split_lines(&result.standard_output).filter_map(|line| line.trim().parse().ok()).collect();
                (sizes.len() == apks.len()).then(|| sizes.iter().sum())
            }
            Err(error) => {
                debug_log("android_apk_size_unavailable", "*", &error.to_string());
                None
            }
        }
    }

    /// The device's own time zone, which `dumpsys` prints its dates in; the computer's when
    /// unknown.
    async fn device_time_zone(&self) -> TimeZone {
        let arguments = ["shell", "getprop", "persist.sys.timezone"].map(str::to_owned).to_vec();
        match self.successful(arguments, "info").await {
            Ok(result) => {
                let identifier = result.standard_output.trim();
                match TimeZone::get(identifier) {
                    Ok(zone) => return zone,
                    Err(_) => debug_log("android_time_zone_unknown", "*", identifier),
                }
            }
            Err(error) => debug_log("android_time_zone_unavailable", "*", &error.to_string()),
        }
        TimeZone::system()
    }

    /// Reads the base APK's compiled manifest (a few KB, through the device's `unzip`) for
    /// `<profileable android:shell="true">`. `None`, logged, when it cannot be read.
    async fn manifest_facts(&self, base_apk: &str) -> Option<AndroidBinaryManifestFacts> {
        let cache = || self.manifest_cache.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(cached) = cache().get(base_apk).copied() {
            return Some(cached);
        }
        let facts = self.read_manifest_facts(base_apk).await?;
        let mut cache = cache();
        if cache.len() >= MANIFEST_CACHE_LIMIT {
            cache.clear();
        }
        cache.insert(base_apk.to_owned(), facts);
        Some(facts)
    }

    async fn read_manifest_facts(&self, base_apk: &str) -> Option<AndroidBinaryManifestFacts> {
        let arguments =
            ["-s", &self.serial, "exec-out", "unzip", "-p", base_apk, "AndroidManifest.xml"].map(str::to_owned);
        let command = AndroidScreenshotCommand::new(
            self.adb_path.clone(),
            arguments.to_vec(),
            MANIFEST_OUTPUT_LIMIT_BYTES,
            ICON_DIAGNOSTIC_LIMIT_BYTES,
        );
        match self.icon_executor.run(command, COMMAND_TIMEOUT).await {
            Ok(result) => {
                if !result.termination.succeeded() || result.standard_output_truncated {
                    debug_log("android_manifest_unavailable", "*", &diagnostic_of(&result.standard_error, &[]));
                    return None;
                }
                let facts = AndroidBinaryManifest::facts(&result.standard_output);
                if facts.is_none() {
                    debug_log("android_manifest_unreadable", "*", base_apk);
                }
                facts
            }
            Err(error) => {
                debug_log("android_manifest_unavailable", "*", &error.to_string());
                None
            }
        }
    }

    async fn debuggable_data_size(&self, application_id: &str) -> Option<i64> {
        let mut words = literals(["run-as"]);
        words.push(AndroidShellWord::value(application_id));
        words.extend(literals(["du", "-sk", "."]));
        match self.successful(shell(words), "info").await {
            Ok(result) => {
                let kilobytes = result.standard_output.split_whitespace().next()?.parse::<i64>().ok()?;
                kilobytes.checked_mul(1_024)
            }
            Err(error) => {
                debug_log("android_data_size_unavailable", application_id, &error.to_string());
                None
            }
        }
    }

    pub async fn open_url(&self, url: &str) -> TrailResult<()> {
        if self.reverses_application_dev_server
            && let Some(server) = dev_server_reverse::dev_server_from_opened_url(url)
        {
            self.reverse_if_metro(&server).await;
        }
        let user = self.current_user().await;
        // The URL is external data: the device shell would otherwise read its `&`, `;` and
        // `$(...)` as syntax (and cut a deep link at its first `&`).
        let mut words = literals(["am", "start"]);
        words.extend(user.words());
        words.extend(literals(["-W", "-a", "android.intent.action.VIEW", "-d"]));
        words.push(AndroidShellWord::value(url));
        self.successful_activity_start(shell(words), "open_url").await
    }

    async fn launch(&self, application_id: &str, operation: &'static str) -> TrailResult<()> {
        self.require_installed(application_id, operation).await?;

        let user = self.current_user().await;
        let mut resolve = literals(["cmd", "package", "resolve-activity"]);
        resolve.extend(user.words());
        resolve.extend(literals([
            "--components",
            "-a",
            "android.intent.action.MAIN",
            "-c",
            "android.intent.category.LAUNCHER",
        ]));
        resolve.push(AndroidShellWord::value(application_id));
        let resolution = self.successful(shell(resolve), operation).await?;
        let Some(component) =
            AndroidApplicationParser::resolved_component(&resolution.standard_output, application_id)?
        else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Android application has no MAIN/LAUNCHER activity.",
            )
            .detail("operation", operation)
            .detail("nativeError", limited_native_output(&resolution.standard_output)));
        };

        // Same intent as a launcher tap: apps that branch on ACTION_MAIN (expo-dev-launcher only
        // loads its default bundle URL for it) open as the user would see them.
        let mut start = literals(["am", "start"]);
        start.extend(user.words());
        start.extend(literals([
            "-W",
            "-a",
            "android.intent.action.MAIN",
            "-c",
            "android.intent.category.LAUNCHER",
            "-n",
        ]));
        start.push(AndroidShellWord::value(component));
        self.successful_activity_start(shell(start), operation).await
    }

    async fn terminate(&self, application_id: &str, operation: &'static str) -> TrailResult<()> {
        self.require_installed(application_id, operation).await?;
        let user = self.current_user().await;
        let mut words = literals(["am", "force-stop"]);
        words.extend(user.words());
        words.push(AndroidShellWord::value(application_id));
        self.successful(shell(words), operation).await?;
        Ok(())
    }

    async fn require_installed(&self, application_id: &str, operation: &'static str) -> TrailResult<()> {
        let user = self.current_user().await;
        let result = self
            .execute_adb(pm_path(&user, application_id), operation, COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES)
            .await?;
        let native = native_output(&result);

        if !result.termination.succeeded() {
            if is_adb_transport_result(&result) {
                return Err(native_operation_error(&result, operation));
            }
            if (is_exit_one(&result) && native.trim().is_empty()) || indicates_missing_application(&native) {
                return Err(application_not_installed(application_id));
            }
            return Err(native_operation_error(&result, operation));
        }
        if contains_native_failure(&result) {
            if indicates_missing_application(&native) {
                return Err(application_not_installed(application_id));
            }
            return Err(native_operation_error(&result, operation));
        }

        if !AndroidApplicationParser::is_installed_package_path_output(&result.standard_output)? {
            return Err(application_not_installed(application_id));
        }
        Ok(())
    }

    /// [`successful_adb`](Self::successful_adb) with the usual bounds.
    async fn successful(&self, arguments: Vec<String>, operation: &'static str) -> TrailResult<CommandResult> {
        self.successful_adb(arguments, operation, COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await
    }

    async fn successful_adb(
        &self,
        arguments: Vec<String>,
        operation: &'static str,
        timeout: Duration,
        output_limit_bytes: usize,
    ) -> TrailResult<CommandResult> {
        let result = self.execute_adb(arguments, operation, timeout, output_limit_bytes).await?;
        if !result.termination.succeeded() || contains_native_failure(&result) {
            return Err(native_operation_error(&result, operation));
        }
        Ok(result)
    }

    async fn successful_activity_start(&self, arguments: Vec<String>, operation: &'static str) -> TrailResult<()> {
        let result = self.execute_adb(arguments, operation, COMMAND_TIMEOUT, COMMAND_OUTPUT_LIMIT_BYTES).await?;
        let output = native_output(&result);
        if ACTIVITY_START_TIMEOUT.is_match(&output) {
            return Err(TrailError::new(
                TrailErrorCode::Timeout,
                "The Android activity did not start before ADB timed out.",
            )
            .retryable(true)
            .detail("operation", operation)
            .detail("nativeError", limited_native_output(&output)));
        }
        if !result.termination.succeeded() || contains_native_failure(&result) {
            return Err(native_operation_error(&result, operation));
        }
        if !ACTIVITY_START_SUCCESS.is_match(&result.standard_output) {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "ADB did not confirm that the Android activity started.",
            )
            .detail("operation", operation)
            .detail("nativeError", limited_native_output(&output)));
        }
        Ok(())
    }

    async fn execute_adb(
        &self,
        arguments: Vec<String>,
        operation: &'static str,
        timeout: Duration,
        output_limit_bytes: usize,
    ) -> TrailResult<CommandResult> {
        let mut all = vec!["-s".to_owned(), self.serial.clone()];
        all.extend(arguments);
        let mut command = AndroidCommand::new(self.adb_path.clone(), all);
        command.output_limit_bytes = output_limit_bytes;
        self.runner.run(command, timeout).await.map_err(|error| {
            let mapped = match error.kind {
                CommandErrorKind::TimedOut => {
                    TrailError::new(TrailErrorCode::Timeout, "The Android application operation timed out.")
                        .retryable(true)
                }
                CommandErrorKind::SubprocessFailed => TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The ADB application command could not be executed.",
                )
                .retryable(true),
                CommandErrorKind::InvalidOutputLimit | CommandErrorKind::InvalidEnvironmentKey => {
                    TrailError::new(TrailErrorCode::Internal, "The ADB application command was configured incorrectly.")
                }
            };
            mapped.detail("operation", operation).detail("executorCode", error.code())
        })
    }
}

fn literals<const N: usize>(words: [&'static str; N]) -> Vec<AndroidShellWord> {
    words.map(AndroidShellWord::from).to_vec()
}

fn shell(words: Vec<AndroidShellWord>) -> Vec<String> {
    AndroidShellCommand::new(words).adb_arguments()
}

fn pm_path(user: &AndroidDeviceUser, application_id: &str) -> Vec<String> {
    let mut words = literals(["pm", "path"]);
    words.extend(user.words());
    words.push(AndroidShellWord::value(application_id));
    shell(words)
}

async fn read_package_identifier(apk: &Path) -> Option<String> {
    let path = apk.to_path_buf();
    // The whole archive is read, so off the async threads.
    let read = tokio::task::spawn_blocking(move || AndroidAPKPackageIdentifier::read(&path)).await;
    match read {
        Ok(Ok(identifier)) => {
            if AndroidApplicationParser::is_valid_application_id(&identifier) {
                return Some(identifier);
            }
            debug_log("android_apk_package_invalid", "*", &format!("manifest package={identifier}"));
            None
        }
        Ok(Err(error)) => {
            debug_log("android_apk_package_unreadable", "*", &error.to_string());
            None
        }
        Err(error) => {
            debug_log("android_apk_package_unreadable", "*", &error.to_string());
            None
        }
    }
}

/// The package manager must say "Success" on a line of its own, over a `result` that already ended
/// well and names no failure. Not always the last one: for an APK with its `.idsig` beside it, adb
/// installs incrementally and reports the time after it.
fn require_confirmed_success(result: &CommandResult, operation: &str) -> TrailResult<()> {
    if split_lines(&result.standard_output).any(|line| line.trim() == "Success") {
        Ok(())
    } else {
        Err(native_operation_error(result, operation))
    }
}

fn require_running_pid(result: &CommandResult, application_id: &str, operation: &str) -> TrailResult<()> {
    let output = result.standard_output.trim();
    let native = native_output(result);
    if !result.termination.succeeded() {
        if is_adb_transport_result(result) {
            return Err(native_operation_error(result, operation));
        }
        if is_exit_one(result) && native.trim().is_empty() {
            return Err(application_not_running(application_id));
        }
        return Err(native_operation_error(result, operation));
    }
    if contains_native_failure(result) {
        return Err(native_operation_error(result, operation));
    }
    if output.is_empty() {
        return Err(application_not_running(application_id));
    }
    let all_pids =
        output.split_whitespace().all(|token| token.chars().all(char::is_numeric) && token.parse::<i64>().is_ok());
    if !all_pids {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "pidof returned an invalid Android process identifier.",
        )
        .detail("operation", operation)
        .detail("nativeError", limited_native_output(output)));
    }
    Ok(())
}

fn native_operation_error(result: &CommandResult, operation: &str) -> TrailError {
    let native = native_output(result);
    if is_adb_transport_result(result) {
        return TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            "The ADB transport became unavailable during an application operation.",
        )
        .retryable(true)
        .detail("operation", operation)
        .detail("termination", termination_description(result))
        .detail("nativeError", limited_native_output(&native));
    }
    if operation == "install"
        && let Some(failure) = classified_install_failure(&native)
    {
        return failure;
    }
    let code = if indicates_missing_application(&native) {
        TrailErrorCode::ApplicationNotInstalled
    } else if operation == "activate" && MISSING_TASK.is_match(&native) {
        TrailErrorCode::ApplicationNotRunning
    } else {
        TrailErrorCode::CapabilityUnavailable
    };
    TrailError::new(code, "The Android application operation failed.")
        .detail("operation", operation)
        .detail("nativeError", limited_native_output(&native))
}

/// `Failure [INSTALL_FAILED_VERSION_DOWNGRADE: Downgrade detected: ...]`: the package manager's
/// machine code (not localized text) says why the APK was refused. Each known one becomes a specific
/// error with a `reason` and a `remediation`. Trail never uninstalls or erases by itself to get
/// past one: that is the user's call.
pub fn classified_install_failure(output: &str) -> Option<TrailError> {
    let adb_code = INSTALL_FAILURE.find(output)?.as_str();
    let (code, reason, message, remediation) = match adb_code {
        "INSTALL_FAILED_VERSION_DOWNGRADE" => (
            TrailErrorCode::InvalidArgument,
            "version_downgrade",
            "The device has a newer version of this application than the APK.",
            "Install an APK with a higher versionCode, or uninstall the installed application first (that erases its data; Trail never does it by itself).",
        ),
        "INSTALL_FAILED_UPDATE_INCOMPATIBLE" | "INSTALL_FAILED_SHARED_USER_INCOMPATIBLE" => (
            TrailErrorCode::InvalidArgument,
            "signature_mismatch",
            "The APK is signed with a different key than the installed application.",
            "Sign the APK with the installed application's key, or uninstall the installed application first (that erases its data; Trail never does it by itself).",
        ),
        "INSTALL_FAILED_NO_MATCHING_ABIS" => (
            TrailErrorCode::InvalidArgument,
            "no_matching_abis",
            "The APK has no native libraries for this device's CPU architecture.",
            "Install a build that includes this device's ABI (for example arm64-v8a on an Apple silicon emulator), or use an emulator image of the APK's architecture.",
        ),
        "INSTALL_FAILED_OLDER_SDK" => (
            TrailErrorCode::InvalidArgument,
            "sdk_too_old",
            "The APK needs a newer Android version than this device runs.",
            "Use a device image at or above the APK's minSdkVersion.",
        ),
        "INSTALL_FAILED_INSUFFICIENT_STORAGE" => (
            TrailErrorCode::CapabilityUnavailable,
            "insufficient_storage",
            "The device does not have enough free storage for the APK.",
            "Free space on the device (uninstall applications or wipe its data), then install again.",
        ),
        other if other.starts_with("INSTALL_PARSE_FAILED_") => (
            TrailErrorCode::InvalidArgument,
            "apk_unparseable",
            "The package manager could not read the APK.",
            "Check that the file is a complete, valid, signed APK.",
        ),
        _ => return None,
    };
    Some(
        TrailError::new(code, message)
            .detail("operation", "install")
            .detail("reason", reason)
            .detail("adbCode", adb_code)
            .detail("remediation", remediation)
            .detail("nativeError", limited_native_output(output)),
    )
}

fn application_not_installed(application_id: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ApplicationNotInstalled, "The Android application is not installed.")
        .detail("applicationId", application_id)
}

fn application_not_running(application_id: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ApplicationNotRunning, "The Android application is not running.")
        .detail("applicationId", application_id)
}

fn is_private_runner_application(application_id: &str) -> bool {
    application_id.strip_prefix(RUNNER_APPLICATION_ID).is_some_and(|rest| rest.is_empty() || rest.starts_with('.'))
}

/// A pattern written in this file, so it always compiles.
fn pattern(source: &str) -> Regex {
    #[allow(clippy::expect_used, reason = "the patterns are constants of this file")]
    Regex::new(source).expect("a valid constant pattern")
}

static INSTALL_FAILURE: LazyLock<Regex> = LazyLock::new(|| pattern(r"INSTALL_(?:PARSE_)?FAILED_[A-Z0-9_]+"));
static NATIVE_FAILURE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(
        r"(?im)^\s*(?:error\b|failed\b|failure\b|exception occurred while executing\b|security exception\b|status:\s*timeout\b)",
    )
});
static ADB_TRANSPORT_FAILURE: LazyLock<Regex> = LazyLock::new(|| {
    pattern(
        r#"(?i)device(?:\s+['"][^'"]+['"])?\s+(?:offline|unauthorized|not found)|no devices?/emulators? found|more than one device/emulator|cannot connect to daemon|failed to start daemon|adb server didn't ack|protocol fault|transport(?:\s+endpoint)?\s+(?:error|closed)|connection (?:refused|reset|closed)"#,
    )
});
static ACTIVITY_START_SUCCESS: LazyLock<Regex> = LazyLock::new(|| pattern(r"(?im)^\s*status:\s*ok\s*$"));
static ACTIVITY_START_TIMEOUT: LazyLock<Regex> = LazyLock::new(|| pattern(r"(?im)^\s*status:\s*timeout\s*$"));
static MISSING_APPLICATION: LazyLock<Regex> = LazyLock::new(|| {
    pattern(
        r"(?i)not installed|unknown package|no such package|unable to find package|package[^\r\n]*(?:not found|does not exist)",
    )
});
static MISSING_TASK: LazyLock<Regex> =
    LazyLock::new(|| pattern(r"(?i)(?:no|unknown|missing) task|task[^\r\n]*(?:not found|does not exist)"));

fn contains_native_failure(result: &CommandResult) -> bool {
    NATIVE_FAILURE.is_match(&native_output(result))
}

fn is_adb_transport_result(result: &CommandResult) -> bool {
    matches!(result.termination, CommandTermination::Signaled(_)) || is_adb_transport_failure(&native_output(result))
}

fn is_adb_transport_failure(output: &str) -> bool {
    ADB_TRANSPORT_FAILURE.is_match(output)
}

fn is_exit_one(result: &CommandResult) -> bool {
    result.termination == CommandTermination::Exited(1)
}

fn termination_description(result: &CommandResult) -> String {
    match result.termination {
        CommandTermination::Exited(code) => format!("exit:{code}"),
        CommandTermination::Signaled(signal) => format!("signal:{signal}"),
    }
}

fn indicates_missing_application(output: &str) -> bool {
    MISSING_APPLICATION.is_match(output)
}

fn native_output(result: &CommandResult) -> String {
    [&result.standard_error, &result.standard_output]
        .map(|text| text.trim())
        .into_iter()
        .filter(|text| !text.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

fn limited_native_output(output: &str) -> String {
    output.chars().take(NATIVE_ERROR_LIMIT).collect()
}

/// The first bytes of stderr followed by stdout, as text.
fn diagnostic_of(standard_error: &[u8], standard_output: &[u8]) -> String {
    let bytes: Vec<u8> = standard_error.iter().chain(standard_output).take(NATIVE_ERROR_LIMIT).copied().collect();
    String::from_utf8_lossy(&bytes).into_owned()
}

fn debug_log(event: &'static str, application_id: &str, detail: &str) {
    let sanitized: String = detail.replace('\n', " ").chars().take(NATIVE_ERROR_LIMIT).collect();
    LOG.debug(event, &[("app", LogValue::hash(application_id)), ("detail", private(sanitized))]);
}

/// Every line terminator splits; empty pieces stay.
fn split_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split(['\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}'])
}

fn nonempty_lines(output: &str) -> Vec<&str> {
    split_lines(output).map(str::trim).filter(|line| !line.is_empty()).collect()
}

fn protocol_mismatch(message: &str, output: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
        .detail("operation", "parse_android_application_output")
        .detail("nativeError", limited_native_output(output))
}

/// What one package block of `dumpsys package <id>` says.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidPackageDetails {
    pub first_install_time: Option<SystemTime>,
    pub last_update_time: Option<SystemTime>,
    pub min_sdk: Option<String>,
    pub target_sdk: Option<String>,
    pub debuggable: Option<bool>,
    pub is_system: bool,
    pub version_name: Option<String>,
    pub version_code: Option<String>,
    pub url_schemes: Vec<String>,
    pub link_domains: Vec<String>,
}

#[derive(Deserialize)]
struct ApplicationLabelsPayload {
    applications: Vec<ApplicationLabelEntry>,
}

#[derive(Deserialize)]
struct ApplicationLabelEntry {
    #[serde(rename = "applicationID")]
    application_id: String,
    label: String,
}

/// Reads what `adb shell` prints about applications.
pub struct AndroidApplicationParser;

impl AndroidApplicationParser {
    /// `{"applications":[{"applicationID":…,"label":…}]}` from the Runner's metadata provider.
    /// Entries with an invalid package or a blank label are dropped, so they keep the package name.
    pub fn application_labels(data: &[u8]) -> Result<HashMap<String, String>, serde_json::Error> {
        let payload: ApplicationLabelsPayload = serde_json::from_slice(data)?;
        Ok(payload
            .applications
            .into_iter()
            .filter(|entry| Self::is_valid_application_id(&entry.application_id))
            .filter_map(|entry| {
                let label = entry.label.trim();
                (!label.is_empty()).then(|| (entry.application_id, label.to_owned()))
            })
            .collect())
    }

    pub fn launchable_application_ids(output: &str) -> TrailResult<HashSet<String>> {
        let mut application_ids = HashSet::new();
        let mut reported_empty = false;
        for line in nonempty_lines(output) {
            if line == "No activities found" {
                reported_empty = true;
                continue;
            }
            let Some(application_id) = canonical_component(line) else {
                return Err(protocol_mismatch(
                    "Android package manager returned an invalid launcher component.",
                    output,
                ));
            };
            application_ids.insert(application_id.to_owned());
        }
        if reported_empty && !application_ids.is_empty() {
            return Err(protocol_mismatch(
                "Android package manager returned a contradictory launcher inventory.",
                output,
            ));
        }
        Ok(application_ids)
    }

    /// `PKG <id>` then that app's `versionCode=N …` and `versionName=X` lines, as
    /// `application_versions` of the provider prints them.
    pub fn application_versions(output: &str) -> HashMap<String, AndroidApplicationVersion> {
        let mut result: HashMap<String, AndroidApplicationVersion> = HashMap::new();
        let mut current: Option<&str> = None;
        for line in nonempty_lines(output) {
            if let Some(application_id) = line.strip_prefix("PKG ") {
                current = Some(application_id);
                continue;
            }
            let Some(application_id) = current else { continue };
            let entry = result.entry(application_id.to_owned()).or_default();
            if let Some(name) = line.strip_prefix("versionName=") {
                // The whole rest of the line: a version name may hold spaces.
                if entry.version.is_none() {
                    entry.version = Some(name.to_owned());
                }
            } else if entry.build.is_none() {
                entry.build = field(line, "versionCode=");
            }
        }
        result
    }

    /// The first package block of `dumpsys package <id>` (a later "Hidden system packages" block
    /// repeats fields for the factory copy). Times are the device's local wall clock.
    pub fn package_details(output: &str, time_zone: &TimeZone) -> AndroidPackageDetails {
        let date = |text: &str| {
            let local = jiff::civil::DateTime::strptime("%Y-%m-%d %H:%M:%S", text).ok()?;
            let zoned = local.to_zoned(time_zone.clone()).ok()?;
            Some(SystemTime::from(zoned.timestamp()))
        };
        let (url_schemes, link_domains) = Self::declared_links(output);
        let mut details = AndroidPackageDetails { url_schemes, link_domains, ..AndroidPackageDetails::default() };
        let mut in_package = false;
        for line in nonempty_lines(output) {
            if line.starts_with("Hidden system packages") {
                break;
            }
            if line.starts_with("Package [") {
                in_package = true;
            }
            if !in_package {
                continue;
            }
            if details.version_name.is_none()
                && let Some(name) = line.strip_prefix("versionName=")
            {
                details.version_name = Some(name.to_owned());
            }
            if details.version_code.is_none() {
                details.version_code = field(line, "versionCode=");
            }
            if details.first_install_time.is_none() && line.starts_with("firstInstallTime=") {
                details.first_install_time = date(&line["firstInstallTime=".len()..]);
            } else if details.last_update_time.is_none() && line.starts_with("lastUpdateTime=") {
                details.last_update_time = date(&line["lastUpdateTime=".len()..]);
            } else if details.debuggable.is_none() && line.starts_with("pkgFlags=") {
                details.debuggable = Some(line.contains(" DEBUGGABLE "));
                details.is_system = line.contains(" SYSTEM ");
            } else if details.min_sdk.is_none() && line.contains("minSdk=") {
                details.min_sdk = field(line, "minSdk=");
                details.target_sdk = field(line, "targetSdk=");
            }
        }
        details
    }

    /// `pm path` lines ("package:/data/app/.../base.apk"), base first.
    pub fn apk_paths(output: &str) -> Vec<String> {
        let mut paths: Vec<String> = nonempty_lines(output)
            .into_iter()
            .filter_map(|line| line.strip_prefix("package:"))
            .map(str::to_owned)
            .collect();
        paths.sort_by_key(|path| !path.ends_with("/base.apk"));
        paths
    }

    /// The links the app's activities accept from a browser (`BROWSABLE`), from the Activity
    /// Resolver Table of `dumpsys package <id>`: custom schemes, and the hosts of web ones.
    pub fn declared_links(output: &str) -> (Vec<String>, Vec<String>) {
        #[derive(Default)]
        struct Filter {
            browsable: bool,
            schemes: Vec<String>,
            hosts: Vec<String>,
        }
        fn close(filter: &mut Filter, schemes: &mut Vec<String>, domains: &mut Vec<String>) {
            let closed = std::mem::take(filter);
            if !closed.browsable {
                return;
            }
            for scheme in closed.schemes {
                if ["http", "https"].contains(&scheme.to_lowercase().as_str()) {
                    for host in &closed.hosts {
                        if !domains.contains(host) {
                            domains.push(host.clone());
                        }
                    }
                } else if !schemes.contains(&scheme) {
                    schemes.push(scheme);
                }
            }
        }

        let mut schemes = Vec::new();
        let mut domains = Vec::new();
        let mut in_activities = false;
        let mut filter = Filter::default();
        for raw in split_lines(output) {
            let line = raw.trim();
            if !raw.starts_with(' ') && raw.ends_with(':') {
                // A top-level table: only the activities' one is about links.
                close(&mut filter, &mut schemes, &mut domains);
                in_activities = raw == "Activity Resolver Table:";
                continue;
            }
            if !in_activities {
                continue;
            }
            if line.contains(" filter ") {
                close(&mut filter, &mut schemes, &mut domains);
            } else if line == "Category: \"android.intent.category.BROWSABLE\"" {
                filter.browsable = true;
            } else if line.starts_with("Scheme: \"") {
                filter.schemes.extend(quoted(line));
            } else if line.starts_with("Authority: \"") {
                filter.hosts.extend(quoted(line));
            }
        }
        close(&mut filter, &mut schemes, &mut domains);
        (schemes, domains)
    }

    pub fn third_party_application_ids(output: &str) -> TrailResult<HashSet<String>> {
        nonempty_lines(output)
            .into_iter()
            .map(|line| {
                line.strip_prefix("package:")
                    .filter(|id| Self::is_valid_application_id(id))
                    .map(str::to_owned)
                    .ok_or_else(|| {
                        protocol_mismatch("Android package manager returned an invalid third-party package.", output)
                    })
            })
            .collect()
    }

    pub fn resolved_component(output: &str, expected_application_id: &str) -> TrailResult<Option<String>> {
        let lines = nonempty_lines(output);
        if lines.iter().all(|line| *line == "No activity found" || *line == "No activities found") {
            return Ok(None);
        }
        match lines.as_slice() {
            [line] if canonical_component(line) == Some(expected_application_id) => Ok(Some((*line).to_owned())),
            _ => Err(protocol_mismatch("Android package manager returned an invalid resolved activity.", output)),
        }
    }

    pub fn task_id(application_id: &str, output: &str) -> TrailResult<Option<i64>> {
        for line in nonempty_lines(output) {
            if !line.contains("Task{") && !line.contains("TaskRecord{") {
                continue;
            }
            let tokens: Vec<&str> = line.split_whitespace().collect();
            if !tokens.iter().any(|token| task_identity(token) == Some(application_id)) {
                continue;
            }
            return tokens.iter().find_map(|token| task_identifier(token)).map(Some).ok_or_else(|| {
                protocol_mismatch("Android activity manager returned a task without a valid identifier.", output)
            });
        }
        Ok(None)
    }

    pub fn is_installed_package_path_output(output: &str) -> TrailResult<bool> {
        let lines = nonempty_lines(output);
        for line in &lines {
            if line.strip_prefix("package:").is_none_or(str::is_empty) {
                return Err(protocol_mismatch("Android package manager returned an invalid package path.", output));
            }
        }
        Ok(!lines.is_empty())
    }

    pub fn is_valid_application_id(value: &str) -> bool {
        !value.is_empty()
            && !value.starts_with('.')
            && !value.ends_with('.')
            && !value.contains("..")
            && value.chars().all(|c| c.is_alphabetic() || c.is_numeric() || c == '_' || c == '.')
    }

    pub fn icon_source_revision(output: &str) -> TrailResult<Option<String>> {
        let lines = nonempty_lines(output);
        if lines.is_empty() || lines == ["No result found."] {
            return Ok(None);
        }
        let invalid = || protocol_mismatch("Android Runner returned invalid application icon metadata.", output);
        let row = match lines.as_slice() {
            [line] => line.strip_prefix("Row: 0 ").ok_or_else(invalid)?,
            _ => return Err(invalid()),
        };
        let mut parsed = HashMap::new();
        for field in row.split(',').filter(|field| !field.is_empty()) {
            let (key, value) = field.trim().split_once('=').ok_or_else(invalid)?;
            if key.is_empty() || value.is_empty() {
                return Err(invalid());
            }
            parsed.insert(key, value);
        }
        let number =
            |key: &str| parsed.get(key).copied().filter(|value| value.parse::<u64>().is_ok()).ok_or_else(invalid);
        if parsed.len() != 3 {
            return Err(invalid());
        }
        Ok(Some(format!("{}:{}:{}", number("versionCode")?, number("lastUpdateTime")?, number("iconResourceID")?)))
    }
}

/// The value of the first space-separated `prefix…` word of a line.
fn field(line: &str, prefix: &str) -> Option<String> {
    line.split(' ').find_map(|word| word.strip_prefix(prefix)).map(str::to_owned)
}

fn quoted(line: &str) -> Option<String> {
    let (_, rest) = line.split_once('"')?;
    let (value, _) = rest.split_once('"')?;
    (!value.is_empty()).then(|| value.to_owned())
}

fn task_identity(token: &str) -> Option<&str> {
    if let Some(value) = token.strip_prefix("A=") {
        let identity = value.rsplit(':').next()?;
        return identity.split(['}', ',']).next();
    }
    let (package, _) = token.strip_prefix("I=")?.split_once('/')?;
    Some(package)
}

fn task_identifier(token: &str) -> Option<i64> {
    let digits = token.strip_prefix('#')?;
    let end = digits.find(|c: char| !c.is_numeric()).unwrap_or(digits.len());
    digits[..end].parse().ok()
}

/// The package of a `package/activity` component, when the line is exactly one.
fn canonical_component(line: &str) -> Option<&str> {
    if line.contains([' ', '\t']) {
        return None;
    }
    let (application_id, activity) = line.split_once('/')?;
    let valid_activity = !activity.is_empty()
        && activity != "."
        && activity.chars().all(|c| c.is_alphabetic() || c.is_numeric() || "_.$".contains(c));
    (AndroidApplicationParser::is_valid_application_id(application_id) && valid_activity).then_some(application_id)
}
