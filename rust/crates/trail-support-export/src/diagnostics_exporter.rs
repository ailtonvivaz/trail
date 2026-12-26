//! Builds the diagnostics archive: one `.zip` with what is needed to understand a problem on this
//! machine. One implementation for the CLI, the MCP tool and the desktop app.
//!
//! It holds Trail's log files, the unified log's Trail lines, the host's toolchain facts, what the
//! daemon says about itself and its devices, the recent error lines and Trail's own crash reports.
//! It is the thing to send when Trail misbehaves, so it works when Trail is broken: it never starts
//! the daemon, and a section that cannot be collected is recorded as such in `manifest.json` instead
//! of failing the export.
//!
//! In a release build the archive carries only Trail, by construction: Trail's log files of
//! processes that do not reveal private values, the error lines among them, and JSON built as a
//! [`DiagnosticsFact`](crate::diagnostics_fact::DiagnosticsFact) tree, whose text is always one of
//! the log's typed values. No tool output, unified log, raw crash report or raw registry travels. A
//! development build writes everything.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use trail_base::{
    ContinuousRuntimeClock, OnDrop, RuntimeDeadlineOutcome, SharedClock, runtime_deadline, with_runtime_deadline,
};
use trail_client_models::{
    DaemonHealth, DaemonStatus, DeviceList, HostReadinessReport, TrailClientError, TrailClientErrorCode,
    TrailClientKind, TrailErrorDetail,
};
use trail_host::paths::{TrailPaths, standardized, user_home};
use trail_host::secure_fs::create_private_directory;
use trail_logging::{Area, LogLevel, LogValue, Logger, SUBSYSTEM, level_of_line, reveals_private_values, timestamp};

use crate::diagnostics_commands::{DiagnosticsCommands, HostCommands, write_zip_archive};
use crate::diagnostics_host_facts::{DiagnosticsHostFacts, SystemVersion, bundle_info_of_app};
use crate::diagnostics_release_archive::DiagnosticsReleaseArchive;
use crate::json_text::pretty_json;

pub(crate) static LOG: Logger = Logger::new(Area::Diagnostics, "export");

/// How far back the unified log is read.
const UNIFIED_LOG_WINDOW: &str = "1h";
/// How old a crash report may be and still be collected.
pub(crate) const CRASH_REPORT_AGE: Duration = Duration::from_secs(7 * 24 * 60 * 60);
/// The most error lines `errors.txt` keeps: the newest.
pub(crate) const RECENT_ERROR_LIMIT: usize = 500;
/// The executables whose crash reports are Trail's own: daemon, CLI (and `trail mcp`), the app (its
/// executable is TrailDesktop inside Trail.app) and its Quick Look extension.
pub(crate) const CRASH_PROCESSES: [&str; 4] = ["traild", "trail", "TrailDesktop", "TrailQuickLookThumbnail"];
/// The user's description of the problem, in their own words.
const NOTE_FILE: &str = "description.txt";

/// What a diagnostics export wrote: the archive and, section by section, what is in it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DiagnosticsExport {
    /// The archive, a `.zip`.
    pub path: String,
    pub size_bytes: i64,
    pub sections: Vec<DiagnosticsSection>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DiagnosticsSectionStatus {
    /// The section is in the archive.
    Collected,
    /// There was nothing to collect (no daemon running, no crash report).
    Skipped,
    /// Collecting it failed; `detail` says why. The archive is still valid.
    Failed,
}

impl DiagnosticsSectionStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Collected => "collected",
            Self::Skipped => "skipped",
            Self::Failed => "failed",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DiagnosticsSection {
    pub name: String,
    pub status: DiagnosticsSectionStatus,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

impl DiagnosticsSection {
    pub(crate) fn collected(name: &str, detail: Option<String>) -> Self {
        Self { name: name.to_owned(), status: DiagnosticsSectionStatus::Collected, detail }
    }

    pub(crate) fn skipped(name: &str, detail: impl Into<String>) -> Self {
        Self { name: name.to_owned(), status: DiagnosticsSectionStatus::Skipped, detail: Some(detail.into()) }
    }
}

/// What the export asks the daemon. Only `status` is asked of a daemon that is not running: the
/// export never starts one.
#[async_trait]
pub trait DiagnosticsDaemon: Send + Sync {
    async fn status(&self) -> DaemonStatus;
    /// `None` when the daemon stopped before it answered; the same for the two below.
    async fn health(&self) -> Result<Option<DaemonHealth>, TrailClientError>;
    async fn host_readiness(&self) -> Result<Option<HostReadinessReport>, TrailClientError>;
    async fn devices(&self) -> Result<Option<DeviceList>, TrailClientError>;
}

/// Everything the exporter reads from the machine, so a test can stand in for it.
#[derive(Clone)]
pub struct DiagnosticsEnvironment {
    pub data_directory: PathBuf,
    pub home_directory: PathBuf,
    /// The root the host's toolchain files are read under (`/`).
    pub system_root: PathBuf,
    pub temporary_directory: PathBuf,
    pub now: Arc<dyn Fn() -> SystemTime + Send + Sync>,
    pub product: BTreeMap<String, String>,
    pub clock: SharedClock,
    pub commands: Arc<dyn DiagnosticsCommands>,
    pub daemon: Arc<dyn DiagnosticsDaemon>,
    /// Folder in, archive out.
    pub archive: fn(&Path, &Path) -> io::Result<()>,
}

impl DiagnosticsEnvironment {
    /// The real machine. `daemon_executable` is the `traild` this client runs or would start.
    pub fn live(
        data_directory: PathBuf,
        client: TrailClientKind,
        daemon_executable: Option<PathBuf>,
        daemon: Arc<dyn DiagnosticsDaemon>,
    ) -> Self {
        let executable = std::env::current_exe().ok().map(|path| fs::canonicalize(&path).unwrap_or(path));
        let system_root = PathBuf::from("/");
        let mut product = BTreeMap::new();
        let process = executable.as_deref().and_then(Path::file_stem).map(|name| name.to_string_lossy().into_owned());
        product.insert("process".to_owned(), process.unwrap_or_default());
        product.insert("client".to_owned(), client.as_str().to_owned());
        product.insert("os".to_owned(), SystemVersion::description(&system_root));
        let build = executable.as_deref().and_then(trail_host::identity::build_identity_of);
        product.insert("build".to_owned(), build.unwrap_or_else(|| "unknown".to_owned()));
        product.insert("version".to_owned(), env!("CARGO_PKG_VERSION").to_owned());
        if let Some(executable) = &executable {
            product.insert("executable".to_owned(), executable.display().to_string());
            if let Some(build) = bundle_info_of_app(executable).and_then(|info| info.bundle_version) {
                product.insert("bundleVersion".to_owned(), build);
            }
        }
        if let Some(traild) = daemon_executable {
            product.insert("traild".to_owned(), traild.display().to_string());
            let identity = trail_host::identity::build_identity_of(&traild);
            product.insert("traildBuild".to_owned(), identity.unwrap_or_else(|| "unreadable".to_owned()));
        }
        Self {
            data_directory,
            home_directory: user_home().unwrap_or_default(),
            system_root,
            temporary_directory: std::env::temp_dir(),
            now: Arc::new(SystemTime::now),
            product,
            clock: ContinuousRuntimeClock::shared(),
            commands: Arc::new(HostCommands),
            daemon,
            archive: write_zip_archive,
        }
    }
}

/// `20261120T123456Z`.
pub(crate) fn stamp(date: SystemTime) -> String {
    let mut stamp: String = timestamp(date).chars().take(19).filter(|c| *c != '-' && *c != ':').collect();
    stamp.push('Z');
    stamp
}

/// The name an archive gets when its caller names only a folder: `trail-diagnostics-<UTC>.zip`.
pub fn diagnostics_archive_name(date: SystemTime) -> String {
    format!("trail-diagnostics-{}.zip", stamp(date))
}

fn invalid_path(message: &str) -> TrailClientError {
    let mut error = TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
    error.details = vec![TrailErrorDetail::new("field", "path")];
    error
}

fn archive_failed(error: &io::Error) -> TrailClientError {
    // The error repeats the destination the user chose: private.
    LOG.error(
        "Diagnostics archive could not be written",
        &[("error.type", LogValue::error_type(error)), ("error", LogValue::private(error))],
    );
    let mut failure =
        TrailClientError::new(TrailClientErrorCode::Internal, "The diagnostics archive could not be written.");
    failure.details = vec![TrailErrorDetail::new("reason", "diagnostics_archive_failed")];
    failure
}

/// The archive's file: `destination` itself, or a dated name inside it when it is a folder.
pub(crate) fn archive_url(destination: &Path, date: SystemTime) -> Result<PathBuf, TrailClientError> {
    if destination.is_dir() {
        return Ok(standardized(&destination.join(diagnostics_archive_name(date))));
    }
    if destination.exists() {
        return Err(invalid_path("A file already exists where the diagnostics archive would go; choose another name."));
    }
    if !destination.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("zip")) {
        return Err(invalid_path("The diagnostics archive must be a .zip file or an existing folder."));
    }
    let destination = standardized(destination);
    if !destination.parent().is_some_and(Path::is_dir) {
        return Err(invalid_path("The folder for the diagnostics archive does not exist."));
    }
    Ok(destination)
}

/// Moves `packed` to `archive`, failing when a file appeared there meanwhile: an export never
/// replaces a file.
fn publish(packed: &Path, archive: &Path) -> io::Result<()> {
    match fs::hard_link(packed, archive) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Err(error),
        // Another volume, or one without links: a copy into a file that must be new.
        Err(error) => {
            LOG.debug("Diagnostics archive is copied into place", &[("error", LogValue::error(&error))]);
            let mut target = fs::OpenOptions::new().write(true).create_new(true).open(archive)?;
            let copied = fs::File::open(packed).and_then(|mut source| io::copy(&mut source, &mut target));
            if let Err(error) = copied {
                if let Err(removal) = fs::remove_file(archive) {
                    LOG.debug("Partial diagnostics archive left behind", &[("error", LogValue::error(&removal))]);
                }
                return Err(error);
            }
            Ok(())
        }
    }
}

/// Every log file, a revealing process's `.dev.log` too.
pub(crate) fn log_files(logs: &Path) -> Vec<PathBuf> {
    let entries = match fs::read_dir(logs) {
        Ok(entries) => entries,
        Err(error) => {
            // No folder yet is the common case on a fresh machine; the logs section says so.
            LOG.debug(
                "No log folder to read",
                &[("folder", LogValue::private(logs.display())), ("error.type", LogValue::error(&error))],
            );
            return Vec::new();
        }
    };
    let mut files: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        // A link in the log folder could lead anywhere: only Trail's own files travel.
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
        .filter(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            name.ends_with(".log") || name.ends_with(".log.1")
        })
        .map(|entry| entry.path())
        .collect();
    files.sort_by_key(|file| file.file_name().map(ToOwned::to_owned));
    files
}

/// The newest `RECENT_ERROR_LIMIT` error and fault entries of `files`, oldest first.
pub(crate) fn recent_errors(files: &[PathBuf]) -> Vec<String> {
    let mut entries: Vec<String> = Vec::new();
    for file in files {
        // Leniently: a line cut short by a killed process must not hide the file's errors.
        let text = match fs::read(file) {
            Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
            Err(error) => {
                LOG.debug("Log file unreadable for errors.txt", &[("error.type", LogValue::error(&error))]);
                continue;
            }
        };
        let mut keeping = false;
        for line in text.split('\n') {
            if let Some(level) = level_of_line(line) {
                keeping = level >= LogLevel::Error;
                if keeping {
                    entries.push(line.to_owned());
                }
            } else if keeping
                && !line.is_empty()
                && let Some(last) = entries.last_mut()
            {
                last.push('\n');
                last.push_str(line);
            }
        }
    }
    // Every entry starts with its UTC timestamp, so sorting the text sorts by time.
    entries.sort();
    entries.split_off(entries.len().saturating_sub(RECENT_ERROR_LIMIT))
}

fn copy_into(folder: &Path, files: &[PathBuf]) -> io::Result<()> {
    fs::create_dir_all(folder)?;
    for file in files {
        if let Some(name) = file.file_name() {
            fs::copy(file, folder.join(name))?;
        }
    }
    Ok(())
}

pub(crate) fn failed(name: &str, error: &dyn std::fmt::Display) -> DiagnosticsSection {
    LOG.debug(
        "Diagnostics section failed",
        &[("section", LogValue::private(name)), ("error", LogValue::private(error))],
    );
    DiagnosticsSection {
        name: name.to_owned(),
        status: DiagnosticsSectionStatus::Failed,
        detail: Some(error.to_string()),
    }
}

fn section_of<E: std::fmt::Display>(name: &str, result: Result<(), E>, detail: Option<String>) -> DiagnosticsSection {
    match result {
        Ok(()) => DiagnosticsSection::collected(name, detail),
        Err(error) => failed(name, &error),
    }
}

fn write_json(value: &impl Serialize, file: &Path) -> io::Result<()> {
    let value = serde_json::to_value(value)?;
    fs::write(file, pretty_json(&value))
}

/// Builds the diagnostics archive from what its [`DiagnosticsEnvironment`] reads.
pub struct DiagnosticsExporter {
    pub(crate) environment: DiagnosticsEnvironment,
}

impl DiagnosticsExporter {
    pub fn new(environment: DiagnosticsEnvironment) -> Self {
        Self { environment }
    }

    /// Writes the archive. `destination` is the archive's file, or a folder to put it in under a
    /// dated name; without one the archive goes to `<data folder>/diagnostics/`. An existing file is
    /// never replaced. `note` is the user's own words about the problem, written as they are to
    /// `description.txt`.
    pub async fn export(
        &self,
        destination: Option<&Path>,
        note: Option<&str>,
    ) -> Result<DiagnosticsExport, TrailClientError> {
        let environment = &self.environment;
        let target = match destination {
            Some(destination) => destination.to_path_buf(),
            None => {
                let folder = TrailPaths::new(&environment.data_directory).diagnostics();
                fs::create_dir_all(&folder).map_err(|error| archive_failed(&error))?;
                folder
            }
        };
        let date = (environment.now)();
        let archive = archive_url(&target, date)?;
        let name = format!("trail-diagnostics-{}", stamp(date));
        let workspace = environment.temporary_directory.join(format!("{name}-{}", uuid::Uuid::new_v4()));
        let staging = workspace.join(&name);
        create_private_directory(&workspace)
            .and_then(|()| create_private_directory(&staging))
            .map_err(|error| archive_failed(&io::Error::other(error.to_string())))?;
        let _cleanup = OnDrop::new({
            let workspace = workspace.clone();
            move || {
                if let Err(error) = fs::remove_dir_all(&workspace) {
                    LOG.debug(
                        "Diagnostics staging folder left behind",
                        &[("path", LogValue::private(workspace.display())), ("error.type", LogValue::error(&error))],
                    );
                }
            }
        });

        // Read once, from the same flag that renders every typed value of the archive: the archive's
        // mode and what its facts reveal can never disagree.
        let sections = if reveals_private_values() {
            let sections = self.collect_development(&staging, date).await;
            self.write_manifest(&sections, date, &staging).map_err(|error| archive_failed(&error))?;
            sections
        } else {
            let release = DiagnosticsReleaseArchive::new(&staging);
            let sections = self.collect_release(&release, date).await;
            release
                .write(&self.release_manifest(&sections, date), "manifest.json")
                .map_err(|error| archive_failed(&error))?;
            sections
        };
        // The user wrote it and chose to send it.
        if let Some(note) = note.map(str::trim).filter(|note| !note.is_empty()) {
            fs::write(staging.join(NOTE_FILE), format!("{note}\n")).map_err(|error| archive_failed(&error))?;
        }

        let packed = workspace.join(format!("{name}.zip"));
        let write = environment.archive;
        let (folder, output, published) = (staging.clone(), packed.clone(), archive.clone());
        tokio::task::spawn_blocking(move || write(&folder, &output).and_then(|()| publish(&output, &published)))
            .await
            .map_err(io::Error::other)
            .and_then(|result| result)
            .map_err(|error| archive_failed(&error))?;
        let size_bytes = match fs::metadata(&archive) {
            Ok(metadata) => i64::try_from(metadata.len()).unwrap_or(i64::MAX),
            Err(error) => {
                LOG.debug("Diagnostics archive size unreadable", &[("error.type", LogValue::error(&error))]);
                0
            }
        };
        let count = |status| sections.iter().filter(|section| section.status == status).count();
        LOG.notice(
            "Diagnostics exported",
            &[
                ("bytes", LogValue::public(size_bytes)),
                ("collected", LogValue::public(count(DiagnosticsSectionStatus::Collected))),
                ("failed", LogValue::public(count(DiagnosticsSectionStatus::Failed))),
            ],
        );
        Ok(DiagnosticsExport { path: archive.display().to_string(), size_bytes, sections })
    }

    pub(crate) fn logs_directory(&self) -> PathBuf {
        TrailPaths::new(&self.environment.data_directory).logs()
    }

    pub(crate) fn registry(&self) -> PathBuf {
        TrailPaths::new(&self.environment.data_directory).registry()
    }

    /// Everything, as it is: the archive of a development build.
    async fn collect_development(&self, staging: &Path, now: SystemTime) -> Vec<DiagnosticsSection> {
        let mut sections = vec![
            self.collect_logs(staging),
            self.collect_recent_errors(staging),
            self.collect_unified_log(staging).await,
            self.collect_host(staging).await,
        ];
        sections.extend(self.collect_daemon(staging).await);
        sections.push(self.collect_crash_reports(staging, now));
        sections
    }

    fn collect_logs(&self, staging: &Path) -> DiagnosticsSection {
        let logs = self.logs_directory();
        let files = log_files(&logs);
        if files.is_empty() {
            return DiagnosticsSection::skipped("logs", format!("No log file under {}.", logs.display()));
        }
        section_of("logs", copy_into(&staging.join("logs"), &files), Some(format!("{} files", files.len())))
    }

    /// The `error` and `fault` entries of every log file, oldest first, with their continuation
    /// lines: the first thing to read.
    fn collect_recent_errors(&self, staging: &Path) -> DiagnosticsSection {
        let recent = recent_errors(&log_files(&self.logs_directory()));
        if recent.is_empty() {
            return DiagnosticsSection::skipped("errors", "No error line in the log files.");
        }
        let written = fs::write(staging.join("errors.txt"), format!("{}\n", recent.join("\n")));
        section_of("errors", written, Some(format!("{} lines", recent.len())))
    }

    async fn collect_unified_log(&self, staging: &Path) -> DiagnosticsSection {
        if !cfg!(target_os = "macos") {
            return DiagnosticsSection::skipped("oslog", "Only macOS has a unified log.");
        }
        let file = staging.join("oslog.txt");
        let predicate = format!("subsystem == \"{SUBSYSTEM}\"");
        let arguments = [
            "show",
            "--last",
            UNIFIED_LOG_WINDOW,
            "--style",
            "compact",
            "--info",
            "--debug",
            "--predicate",
            &predicate,
        ];
        let outcome =
            self.environment.commands.run_to_file("/usr/bin/log", &arguments, Duration::from_secs(45), &file).await;
        let size = match fs::metadata(&file) {
            Ok(metadata) => metadata.len(),
            // `log show` could not even start: there is no file.
            Err(error) => {
                LOG.debug("Unified log file missing", &[("error.type", LogValue::error(&error))]);
                0
            }
        };
        if size > 0 {
            // What was written stays, even when `log show` was cut short.
            return DiagnosticsSection::collected("oslog", outcome.failure);
        }
        if file.exists()
            && let Err(error) = fs::remove_file(&file)
        {
            LOG.debug("Empty unified log file left in the archive", &[("error.type", LogValue::error(&error))]);
        }
        match outcome.failure {
            None => DiagnosticsSection::skipped("oslog", "No Trail line in the unified log."),
            Some(failure) => DiagnosticsSection {
                name: "oslog".to_owned(),
                status: DiagnosticsSectionStatus::Failed,
                detail: Some(failure),
            },
        }
    }

    async fn collect_host(&self, staging: &Path) -> DiagnosticsSection {
        let folder = staging.join("host");
        if let Err(error) = fs::create_dir_all(&folder) {
            return failed("host", &error);
        }
        // Not `-a`: it names the computer, often after its owner.
        let kernel: (&str, &str, &[&str]) = ("uname.txt", "/usr/bin/uname", &["-srm"]);
        let mac_commands: [(&str, &str, &[&str]); 7] = [
            ("sw_vers.txt", "/usr/bin/sw_vers", &[]),
            kernel,
            ("xcode-select.txt", "/usr/bin/xcode-select", &["-p"]),
            ("xcodebuild-version.txt", "/usr/bin/xcodebuild", &["-version"]),
            ("xcode-system-resources.txt", "/usr/sbin/pkgutil", &["--pkg-info", "com.apple.pkg.XcodeSystemResources"]),
            ("simctl-runtimes.txt", "/usr/bin/xcrun", &["simctl", "list", "runtimes"]),
            // JSON, so the export can leave out the names users give their simulators.
            ("simctl-devices.json", "/usr/bin/xcrun", &["simctl", "list", "devices", "available", "-j"]),
        ];
        let linux_commands = [kernel, ("os-release.txt", "/usr/bin/cat", &["/etc/os-release"])];
        let commands: &[_] = if cfg!(target_os = "macos") {
            &mac_commands
        } else if cfg!(windows) {
            &[]
        } else {
            &linux_commands
        };
        let mut failures = Vec::new();
        if cfg!(windows) {
            // Windows answers this itself, with no tool to run.
            let version = trail_host::operating_system_version_string().unwrap_or_else(|| "unknown".to_owned());
            if let Err(error) = fs::write(folder.join("windows-version.txt"), format!("{version}\n")) {
                LOG.debug("Host fact file not written", &[("error.type", LogValue::error(&error))]);
                failures.push("windows-version.txt");
            }
        }
        for (file, executable, arguments) in commands.iter().copied() {
            let outcome = self.environment.commands.run(executable, arguments, Duration::from_secs(20)).await;
            let mut text = outcome.text;
            if let Some(failure) = outcome.failure {
                failures.push(file);
                if !text.is_empty() && !text.ends_with('\n') {
                    text.push('\n');
                }
                text.push_str(&format!("[{failure}]\n"));
            }
            if let Err(error) = fs::write(folder.join(file), text) {
                LOG.debug("Host fact file not written", &[("error.type", LogValue::error(&error))]);
                failures.push(file);
            }
        }
        if !cfg!(target_os = "macos") {
            // The rest is about Xcode.
            let detail = (!failures.is_empty()).then(|| format!("Without: {}.", failures.join(", ")));
            return DiagnosticsSection::collected("host", detail);
        }
        let summary = DiagnosticsHostFacts::read(&self.environment.system_root).summary_lines().join("\n");
        if let Err(error) = fs::write(folder.join("summary.txt"), format!("{summary}\n")) {
            LOG.debug("Host fact file not written", &[("error.type", LogValue::error(&error))]);
            failures.push("summary.txt");
        }
        let detail = (!failures.is_empty()).then(|| format!("Without: {}.", failures.join(", ")));
        DiagnosticsSection::collected("host", detail)
    }

    async fn collect_daemon(&self, staging: &Path) -> Vec<DiagnosticsSection> {
        let folder = staging.join("trail");
        if let Err(error) = fs::create_dir_all(&folder) {
            return vec![failed("daemon", &error)];
        }
        let daemon = &self.environment.daemon;
        let status = daemon.status().await;
        let mut sections =
            vec![section_of("daemon-status", write_json(&status, &folder.join("daemon-status.json")), None)];

        // The registry names the daemon (pid, port, build, when it came up). It holds no secret: the
        // token is another file, which is never copied.
        let registry = self.registry();
        sections.push(if registry.exists() {
            section_of("daemon-registry", fs::copy(&registry, folder.join("registry.json")).map(drop), None)
        } else {
            DiagnosticsSection::skipped("daemon-registry", "No daemon registered.")
        });

        if !matches!(status, DaemonStatus::Running { .. }) {
            sections.extend(not_running_sections());
            return sections;
        }
        let asked = daemon.clone();
        let read = async move { asked.health().await };
        sections.push(
            self.daemon_section("daemon-health", Duration::from_secs(5), read, |value| {
                write_json(&value, &folder.join("daemon-health.json"))
            })
            .await,
        );
        let asked = daemon.clone();
        let read = async move { asked.host_readiness().await };
        sections.push(
            self.daemon_section("doctor", Duration::from_secs(30), read, |value| {
                write_json(&value, &folder.join("doctor.json"))
            })
            .await,
        );
        let asked = daemon.clone();
        let read = async move { asked.devices().await };
        sections.push(
            self.daemon_section("devices", Duration::from_secs(15), read, |value| {
                write_json(&value, &folder.join("devices.json"))
            })
            .await,
        );
        sections
    }

    /// Asks the daemon within `limit`, so one section that hangs cannot hold the whole export, and
    /// hands the answer to `store`.
    pub(crate) async fn daemon_section<T: Send + 'static>(
        &self,
        name: &str,
        limit: Duration,
        read: impl Future<Output = Result<Option<T>, TrailClientError>> + Send + 'static,
        store: impl FnOnce(T) -> io::Result<()>,
    ) -> DiagnosticsSection {
        let clock = self.environment.clock.clone();
        let nanoseconds = u64::try_from(limit.as_nanos()).unwrap_or(u64::MAX);
        let deadline = runtime_deadline(nanoseconds, clock.as_ref());
        match with_runtime_deadline(deadline, clock, read).await {
            RuntimeDeadlineOutcome::Completed(Ok(Some(value))) => section_of(name, store(value), None),
            RuntimeDeadlineOutcome::Completed(Ok(None)) => {
                DiagnosticsSection::skipped(name, "The daemon stopped before it answered.")
            }
            RuntimeDeadlineOutcome::Completed(Err(error)) => failed(name, &error),
            RuntimeDeadlineOutcome::TimedOut => {
                let mut error =
                    TrailClientError::new(TrailClientErrorCode::Timeout, "The daemon did not answer in time.");
                error.details = vec![TrailErrorDetail::new("reason", "diagnostics_section_timed_out")];
                failed(name, &error)
            }
        }
    }

    /// Trail's own crash reports of the last 7 days; `None` when there is no report folder.
    pub(crate) fn recent_crash_reports(&self, now: SystemTime) -> Option<Vec<PathBuf>> {
        let reports = self.environment.home_directory.join("Library").join("Logs").join("DiagnosticReports");
        if !reports.exists() {
            return None;
        }
        let entries = match fs::read_dir(&reports) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug("Crash report folder unreadable", &[("error", LogValue::error(&error))]);
                return None;
            }
        };
        let mut files: Vec<PathBuf> = entries
            .filter_map(Result::ok)
            .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
            .map(|entry| entry.path())
            .filter(|file| {
                let name = file.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default();
                let report = file.extension().is_some_and(|e| e == "ips" || e == "crash" || e == "diag");
                if !report || crash_process(&name).is_none() {
                    return false;
                }
                match fs::metadata(file).and_then(|metadata| metadata.modified()) {
                    // A date ahead of the clock counts as recent.
                    Ok(modified) => now.duration_since(modified).map_or(true, |age| age <= CRASH_REPORT_AGE),
                    Err(error) => {
                        LOG.debug("Crash report date unreadable", &[("error.type", LogValue::error(&error))]);
                        false
                    }
                }
            })
            .collect();
        files.sort_by_key(|file| file.file_name().map(ToOwned::to_owned));
        Some(files)
    }

    fn collect_crash_reports(&self, staging: &Path, now: SystemTime) -> DiagnosticsSection {
        let Some(recent) = self.recent_crash_reports(now) else {
            return DiagnosticsSection::skipped("crashes", "No crash report folder.");
        };
        if recent.is_empty() {
            return DiagnosticsSection::skipped("crashes", "No Trail crash report in the last 7 days.");
        }
        let detail = Some(format!("{} reports", recent.len()));
        section_of("crashes", copy_into(&staging.join("crashes"), &recent), detail)
    }

    fn write_manifest(&self, sections: &[DiagnosticsSection], date: SystemTime, staging: &Path) -> io::Result<()> {
        let mut created: String = timestamp(date).chars().take(19).collect();
        created.push('Z');
        let manifest = serde_json::json!({
            "createdAt": created,
            "subsystem": SUBSYSTEM,
            "dataDirectory": self.environment.data_directory.display().to_string(),
            "product": self.environment.product,
            "limits": {
                "unifiedLog": format!("last {UNIFIED_LOG_WINDOW}"),
                "crashReports": "last 7 days",
                "recentErrors": format!("{RECENT_ERROR_LIMIT} lines"),
            },
            "sections": sections,
        });
        write_json(&manifest, &staging.join("manifest.json"))
    }
}

/// The sections that need a running daemon, when there is none.
pub(crate) fn not_running_sections() -> impl Iterator<Item = DiagnosticsSection> {
    ["daemon-health", "doctor", "devices"]
        .into_iter()
        .map(|name| DiagnosticsSection::skipped(name, "The daemon is not running; the export does not start it."))
}

/// The Trail process a crash report's file name starts with.
pub(crate) fn crash_process(name: &str) -> Option<&'static str> {
    CRASH_PROCESSES
        .into_iter()
        .find(|process| name.strip_prefix(process).is_some_and(|rest| rest.starts_with('-') || rest.starts_with('_')))
}
