//! The only writer of a release diagnostics archive, and its sections.
//!
//! The writer takes a [`DiagnosticsFact`], whose text leaves come only through the log's type gate,
//! or a Trail log file that a process which does not reveal private values wrote. It has no way to
//! write a `String`, copy another file or save a tool's output, so the release path cannot reach for
//! one by mistake.

use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::Value;
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use trail_client_models::{
    DaemonHealth, DaemonStatus, DeviceList, HostReadinessReport, ResponseMetadata, SafeDiagnostic,
    TrailClientErrorCode, TrailClientKind, TrailProtocolVersion,
};
use trail_logging::{LogValue, is_revealing_file_name};

use crate::diagnostics_exporter::{
    CRASH_PROCESSES, CRASH_REPORT_AGE, DiagnosticsExporter, DiagnosticsSection, LOG, RECENT_ERROR_LIMIT, crash_process,
    failed, log_files, not_running_sections, recent_errors,
};
use crate::diagnostics_fact::{DiagnosticsFact as Fact, integer};
use crate::diagnostics_host_facts::{BundleInfo, DiagnosticsHostFacts, SystemVersion, read_plist};

/// A log file that may travel: not `<process>.dev.log`, the file of a process that reveals private
/// values. Only [`travelling`] makes one.
pub(crate) struct LogFile(PathBuf);

pub(crate) fn travelling(files: Vec<PathBuf>) -> Vec<LogFile> {
    files
        .into_iter()
        .filter(|file| file.file_name().is_some_and(|name| !is_revealing_file_name(&name.to_string_lossy())))
        .map(LogFile)
        .collect()
}

pub(crate) struct DiagnosticsReleaseArchive {
    root: PathBuf,
}

impl DiagnosticsReleaseArchive {
    pub(crate) fn new(root: &Path) -> Self {
        Self { root: root.to_path_buf() }
    }

    /// `path` is relative to the archive's root, with `/` between its parts.
    pub(crate) fn write(&self, fact: &Fact, path: &'static str) -> io::Result<()> {
        let file = path.split('/').fold(self.root.clone(), |file, part| file.join(part));
        if let Some(folder) = file.parent() {
            fs::create_dir_all(folder)?;
        }
        fs::write(file, fact.json())
    }

    fn copy(&self, logs: &[LogFile]) -> io::Result<()> {
        let folder = self.root.join("logs");
        fs::create_dir_all(&folder)?;
        for LogFile(file) in logs {
            if let Some(name) = file.file_name() {
                fs::copy(file, folder.join(name))?;
            }
        }
        Ok(())
    }

    /// `errors.txt`, from the same files that travel. Returns how many entries it holds.
    fn write_recent_errors(&self, logs: &[LogFile]) -> io::Result<usize> {
        let files: Vec<PathBuf> = logs.iter().map(|LogFile(file)| file.clone()).collect();
        let recent = recent_errors(&files);
        if !recent.is_empty() {
            fs::write(self.root.join("errors.txt"), format!("{}\n", recent.join("\n")))?;
        }
        Ok(recent.len())
    }
}

const SECTION_NAMES: [&str; 11] = [
    "logs", "errors", "oslog", "host", "daemon", "daemon-status", "daemon-registry", "daemon-health", "doctor",
    "devices", "crashes",
];
const ADAPTER_IDS: [&str; 2] = ["ios-simulator", "android-emulator"];
const SIMULATOR_PLATFORMS: [&str; 5] = ["iOS", "tvOS", "watchOS", "xrOS", "visionOS"];
const SIMULATOR_STATES: [&str; 5] = ["Booted", "Shutdown", "Booting", "ShuttingDown", "Creating"];
const EXCEPTION_TYPES: [&str; 7] = [
    "EXC_CRASH", "EXC_BAD_ACCESS", "EXC_BREAKPOINT", "EXC_BAD_INSTRUCTION", "EXC_ARITHMETIC", "EXC_GUARD",
    "EXC_RESOURCE",
];
const SIGNALS: [&str; 7] = ["SIGABRT", "SIGSEGV", "SIGBUS", "SIGTRAP", "SIGILL", "SIGKILL", "SIGFPE"];
/// The most frames of the crashed thread a summary keeps.
const CRASH_FRAME_LIMIT: usize = 64;

struct SimulatorRuntime {
    identifier: Option<String>,
    platform: Option<String>,
    version: Option<String>,
    build: Option<String>,
    is_available: Option<bool>,
}

impl SimulatorRuntime {
    fn fact(&self) -> Fact {
        Fact::Object(vec![
            ("platform", Fact::one_of(self.platform.as_deref(), &SIMULATOR_PLATFORMS)),
            ("version", Fact::version(self.version.as_deref())),
            ("build", Fact::version(self.build.as_deref())),
            ("isAvailable", Fact::flag_if_present(self.is_available)),
        ])
    }
}

fn text<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

fn number(value: &Value, key: &str) -> Option<i64> {
    value.get(key).and_then(integer)
}

fn list<'a>(value: &'a Value, key: &str) -> &'a [Value] {
    value.get(key).and_then(Value::as_array).map_or(&[], Vec::as_slice)
}

impl DiagnosticsExporter {
    pub(crate) async fn collect_release(
        &self,
        archive: &DiagnosticsReleaseArchive,
        now: SystemTime,
    ) -> Vec<DiagnosticsSection> {
        let mut sections = Vec::new();
        let directory = self.logs_directory();
        let logs = travelling(log_files(&directory));
        sections.push(if logs.is_empty() {
            DiagnosticsSection::skipped("logs", format!("No release log file under {}.", directory.display()))
        } else {
            match archive.copy(&logs) {
                Ok(()) => DiagnosticsSection::collected("logs", Some(format!("{} files", logs.len()))),
                Err(error) => failed("logs", &error),
            }
        });
        sections.push(match archive.write_recent_errors(&logs) {
            Ok(0) => DiagnosticsSection::skipped("errors", "No error line in the log files."),
            Ok(count) => DiagnosticsSection::collected("errors", Some(format!("{count} lines"))),
            Err(error) => failed("errors", &error),
        });
        // The unified log holds the lines of every Trail process, a revealing one's too.
        sections.push(DiagnosticsSection::skipped("oslog", "The unified log is left out of a release archive."));
        let host = self.host_fact().await;
        sections.push(written("host", archive.write(&host, "host/facts.json")));
        sections.extend(self.collect_release_daemon(archive).await);
        sections.push(self.collect_release_crashes(archive, now));
        sections
    }

    async fn host_fact(&self) -> Fact {
        let commands = &self.environment.commands;
        let limit = Duration::from_secs(20);
        let os = SystemVersion::read(&self.environment.system_root);
        let numbers = os.numbers();
        let selected = commands.run("/usr/bin/xcode-select", &["-p"], limit).await;
        let selected_path = if selected.failure.is_none() { selected.text.trim() } else { "" };
        let selected_where = if selected_path.is_empty() {
            "none"
        } else if selected_path.starts_with("/Applications/") {
            "applications"
        } else {
            "elsewhere"
        };
        // `.../Xcode.app/Contents/Developer` -> `.../Xcode.app/Contents/Info.plist`. The path is
        // read, never written.
        let selected_info = (!selected_path.is_empty())
            .then(|| Path::new(selected_path).parent().and_then(|folder| read_plist(&folder.join("Info.plist"))))
            .flatten()
            .map(|plist| BundleInfo::new(&plist));
        let selected_info = selected_info.as_ref();

        let package = commands
            .run("/usr/sbin/pkgutil", &["--pkg-info", "com.apple.pkg.XcodeSystemResources"], limit)
            .await;
        let package_version = if package.failure.is_none() {
            package.text.lines().find_map(|line| line.strip_prefix("version: ")).map(str::trim)
        } else {
            None
        };

        let runtimes = self.simulator_runtimes().await;
        let architecture = match std::env::consts::ARCH {
            "aarch64" => "arm64",
            other => other,
        };
        Fact::Object(vec![
            (
                "macOS",
                Fact::Object(vec![
                    ("major", Fact::integer(numbers.map(|numbers| numbers[0]))),
                    ("minor", Fact::integer(numbers.map(|numbers| numbers[1]))),
                    ("patch", Fact::integer(numbers.map(|numbers| numbers[2]))),
                    ("build", Fact::version(os.build.as_deref())),
                ]),
            ),
            ("architecture", Fact::one_of(Some(architecture), &["arm64", "x86_64"])),
            (
                "selectedXcode",
                Fact::Object(vec![
                    ("location", Fact::literal(selected_where)),
                    ("version", Fact::version(selected_info.and_then(|info| info.short_version.as_deref()))),
                    ("xcode", Fact::version(selected_info.and_then(|info| info.xcode.as_deref()))),
                    ("build", Fact::version(selected_info.and_then(|info| info.xcode_build.as_deref()))),
                ]),
            ),
            ("xcodeSystemResources", Fact::version(package_version)),
            ("toolchain", DiagnosticsHostFacts::read(&self.environment.system_root).fact()),
            ("simulatorRuntimes", Fact::List(runtimes.iter().map(SimulatorRuntime::fact).collect())),
            ("simulators", self.simulator_devices(&runtimes).await),
        ])
    }

    async fn simulator_runtimes(&self) -> Vec<SimulatorRuntime> {
        let Some(document) = self.simctl_json(&["simctl", "list", "runtimes", "-j"]).await else {
            return Vec::new();
        };
        list(&document, "runtimes")
            .iter()
            .map(|runtime| SimulatorRuntime {
                identifier: text(runtime, "identifier").map(str::to_owned),
                platform: text(runtime, "platform").map(str::to_owned),
                version: text(runtime, "version").map(str::to_owned),
                build: text(runtime, "buildversion").map(str::to_owned),
                is_available: runtime.get("isAvailable").and_then(Value::as_bool),
            })
            .collect()
    }

    /// Each simulator by its UDID and state, and its runtime as platform and version. Never its
    /// name, which users choose, nor its folders.
    async fn simulator_devices(&self, runtimes: &[SimulatorRuntime]) -> Fact {
        let Some(document) = self.simctl_json(&["simctl", "list", "devices", "available", "-j"]).await else {
            return Fact::Absent;
        };
        let Some(by_runtime) = document.get("devices").and_then(Value::as_object) else { return Fact::Absent };
        let mut identifiers: Vec<&String> = by_runtime.keys().collect();
        identifiers.sort();
        let mut devices = Vec::new();
        for identifier in identifiers {
            let runtime = runtimes.iter().find(|runtime| runtime.identifier.as_deref() == Some(identifier));
            for device in list(&document["devices"], identifier) {
                devices.push(Fact::Object(vec![
                    ("udid", Fact::id(text(device, "udid"))),
                    ("state", Fact::one_of(text(device, "state"), &SIMULATOR_STATES)),
                    (
                        "platform",
                        runtime.map_or(Fact::Absent, |runtime| {
                            Fact::one_of(runtime.platform.as_deref(), &SIMULATOR_PLATFORMS)
                        }),
                    ),
                    ("runtimeVersion", Fact::version(runtime.and_then(|runtime| runtime.version.as_deref()))),
                ]));
            }
        }
        Fact::List(devices)
    }

    async fn simctl_json(&self, arguments: &[&str]) -> Option<Value> {
        let outcome = self.environment.commands.run("/usr/bin/xcrun", arguments, Duration::from_secs(20)).await;
        if outcome.failure.is_some() {
            LOG.debug(
                "simctl gave no list for the diagnostics",
                &[("arguments.count", LogValue::public(arguments.len()))],
            );
            return None;
        }
        match serde_json::from_str(&outcome.text) {
            Ok(document) => Some(document),
            Err(error) => {
                LOG.debug("simctl list is not JSON", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    async fn collect_release_daemon(&self, archive: &DiagnosticsReleaseArchive) -> Vec<DiagnosticsSection> {
        let daemon = &self.environment.daemon;
        let status = daemon.status().await;
        let mut sections =
            vec![written("daemon-status", archive.write(&status_fact(&status), "trail/daemon-status.json"))];

        let registry = self.registry();
        sections.push(if registry.exists() {
            let copied = fs::read(&registry)
                .and_then(|data| serde_json::from_slice::<Value>(&data).map_err(io::Error::from))
                .and_then(|document| archive.write(&registry_fact(&document), "trail/registry.json"));
            written("daemon-registry", copied)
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
                archive.write(&health_fact(&value), "trail/daemon-health.json")
            })
            .await,
        );
        let asked = daemon.clone();
        let read = async move { asked.host_readiness().await };
        sections.push(
            self.daemon_section("doctor", Duration::from_secs(30), read, |value| {
                archive.write(&readiness_fact(&value), "trail/doctor.json")
            })
            .await,
        );
        let asked = daemon.clone();
        let read = async move { asked.devices().await };
        sections.push(
            self.daemon_section("devices", Duration::from_secs(15), read, |value| {
                archive.write(&device_list_fact(&value), "trail/devices.json")
            })
            .await,
        );
        sections
    }

    fn collect_release_crashes(&self, archive: &DiagnosticsReleaseArchive, now: SystemTime) -> DiagnosticsSection {
        let Some(recent) = self.recent_crash_reports(now) else {
            return DiagnosticsSection::skipped("crashes", "No crash report folder.");
        };
        if recent.is_empty() {
            return DiagnosticsSection::skipped("crashes", "No Trail crash report in the last 7 days.");
        }
        let mut reports = Vec::new();
        let mut unparsed = 0_usize;
        let mut other_formats = 0_usize;
        for file in &recent {
            if file.extension().is_none_or(|extension| extension != "ips") {
                other_formats += 1;
            } else if let Some(report) = crash_fact(file) {
                reports.push(report);
            } else {
                unparsed += 1;
            }
        }
        let summary = Fact::Object(vec![
            ("reports", Fact::List(reports)),
            ("unparsed", Fact::integer(Some(unparsed))),
            ("otherFormats", Fact::integer(Some(other_formats))),
        ]);
        match archive.write(&summary, "crashes/summary.json") {
            Ok(()) => DiagnosticsSection::collected("crashes", Some(format!("{} reports", recent.len()))),
            Err(error) => failed("crashes", &error),
        }
    }

    pub(crate) fn release_manifest(&self, sections: &[DiagnosticsSection], date: SystemTime) -> Fact {
        let product = |key: &str| self.environment.product.get(key).map(String::as_str);
        let numbers = SystemVersion::read(&self.environment.system_root).numbers();
        let days = CRASH_REPORT_AGE.as_secs() / (24 * 60 * 60);
        Fact::Object(vec![
            ("createdAt", Fact::Number(seconds_since_1970(date))),
            ("subsystem", Fact::literal(trail_logging::SUBSYSTEM)),
            ("carriesOnlyTrail", Fact::Flag(true)),
            (
                "product",
                Fact::Object(vec![
                    ("process", Fact::one_of(product("process"), &["trail", "traild", "TrailDesktop"])),
                    (
                        "client",
                        Fact::value(
                            product("client").and_then(TrailClientKind::from_raw).map(|kind| kind.as_str()),
                        ),
                    ),
                    ("build", Fact::id(product("build"))),
                    ("traildBuild", Fact::id(product("traildBuild"))),
                    ("version", Fact::version(product("version"))),
                    ("bundleVersion", Fact::version(product("bundleVersion"))),
                    (
                        "os",
                        Fact::Object(vec![
                            ("major", Fact::integer(numbers.map(|numbers| numbers[0]))),
                            ("minor", Fact::integer(numbers.map(|numbers| numbers[1]))),
                            ("patch", Fact::integer(numbers.map(|numbers| numbers[2]))),
                        ]),
                    ),
                ]),
            ),
            (
                "limits",
                Fact::Object(vec![
                    ("crashReportDays", Fact::integer(Some(days))),
                    ("recentErrorLines", Fact::integer(Some(RECENT_ERROR_LIMIT))),
                ]),
            ),
            // No detail: it can repeat an error's words.
            (
                "sections",
                Fact::List(
                    sections
                        .iter()
                        .map(|section| {
                            Fact::Object(vec![
                                ("name", Fact::one_of(Some(&section.name), &SECTION_NAMES)),
                                ("status", Fact::literal(section.status.as_str())),
                            ])
                        })
                        .collect(),
                ),
            ),
        ])
    }
}

fn written(name: &str, result: io::Result<()>) -> DiagnosticsSection {
    match result {
        Ok(()) => DiagnosticsSection::collected(name, None),
        Err(error) => failed(name, &error),
    }
}

fn seconds_since_1970(date: SystemTime) -> i64 {
    match date.duration_since(UNIX_EPOCH) {
        Ok(after) => i64::try_from(after.as_secs()).unwrap_or(i64::MAX),
        Err(before) => -i64::try_from(before.duration().as_secs()).unwrap_or(i64::MAX),
    }
}

/// The port a URL names, when it names one that is not its scheme's default.
fn port_of(url: &str) -> Option<u16> {
    reqwest::Url::parse(url).ok().and_then(|url| url.port())
}

fn status_fact(status: &DaemonStatus) -> Fact {
    match status {
        DaemonStatus::Stopped {} => Fact::Object(vec![("state", Fact::literal("stopped"))]),
        // Its reason is free text: left out.
        DaemonStatus::Indeterminate { .. } => Fact::Object(vec![("state", Fact::literal("indeterminate"))]),
        DaemonStatus::Running { daemon } => Fact::Object(vec![
            ("state", Fact::literal("running")),
            ("pid", Fact::integer(Some(daemon.process_id))),
            ("port", Fact::integer(port_of(&daemon.base_url))),
            ("daemonBootId", Fact::id(Some(&daemon.daemon_boot_id))),
            ("protocolVersion", protocol_fact(daemon.protocol_version)),
        ]),
    }
}

fn protocol_fact(version: TrailProtocolVersion) -> Fact {
    Fact::Object(vec![
        ("major", Fact::integer(Some(version.major))),
        ("minor", Fact::integer(Some(version.minor))),
    ])
}

fn metadata_fact(metadata: &ResponseMetadata) -> Fact {
    Fact::Object(vec![
        ("protocolVersion", protocol_fact(metadata.protocol_version)),
        ("correlationId", Fact::id(Some(&metadata.correlation_id))),
    ])
}

/// Its code, when it is one of Trail's; never its message or fields.
fn diagnostic_fact(diagnostic: Option<&SafeDiagnostic>) -> Fact {
    let Some(diagnostic) = diagnostic else { return Fact::Absent };
    let code = TrailClientErrorCode::from_raw(&diagnostic.code).map_or("other", |code| code.as_str());
    Fact::Object(vec![("code", Fact::literal(code))])
}

fn health_fact(health: &DaemonHealth) -> Fact {
    let adapters = health.adapters.iter().map(|adapter| {
        Fact::Object(vec![
            ("adapterId", Fact::one_of(Some(&adapter.adapter_id), &ADAPTER_IDS)),
            ("status", Fact::literal(adapter.status.as_str())),
            ("diagnostic", diagnostic_fact(adapter.diagnostic.as_ref())),
        ])
    });
    Fact::Object(vec![
        ("daemonBootId", Fact::id(Some(&health.daemon_boot_id))),
        ("adapters", Fact::List(adapters.collect())),
        ("metadata", metadata_fact(&health.metadata)),
    ])
}

fn readiness_fact(report: &HostReadinessReport) -> Fact {
    let probes = report.probes.iter().map(|probe| {
        Fact::Object(vec![
            ("adapterId", Fact::one_of(Some(&probe.adapter_id), &ADAPTER_IDS)),
            ("platform", Fact::literal(probe.platform.as_str())),
            ("status", Fact::literal(probe.status.as_str())),
            ("availableDeviceCount", Fact::integer(Some(probe.available_device_count))),
            ("diagnostic", diagnostic_fact(probe.diagnostic.as_ref())),
            ("setupReason", Fact::value(probe.setup_reason.map(|reason| reason.as_str()))),
            // Never its path or how it was picked: versions only.
            (
                "toolchain",
                probe.toolchain.as_ref().map_or(Fact::Absent, |toolchain| {
                    Fact::Object(vec![
                        ("version", Fact::version(Some(&toolchain.version))),
                        ("build", Fact::version(toolchain.build.as_deref())),
                        ("payloadSkew", Fact::Flag(toolchain.payload_skew.is_some())),
                    ])
                }),
            ),
        ])
    });
    Fact::Object(vec![
        ("canUseTrail", Fact::Flag(report.can_use_trail)),
        ("configurationRequired", Fact::Flag(report.configuration_required)),
        ("probes", Fact::List(probes.collect())),
        ("metadata", metadata_fact(&report.metadata)),
    ])
}

/// Never a device's name, reference, runtime or hardware model.
fn device_list_fact(list: &DeviceList) -> Fact {
    let devices = list.devices.iter().map(|device| {
        Fact::Object(vec![
            ("deviceId", Fact::id(Some(&device.device_id))),
            ("platform", Fact::literal(device.platform.as_str())),
            ("environment", Fact::literal(device.environment.as_str())),
            ("observedState", Fact::literal(device.observed_state.as_str())),
            ("bootIdentity", Fact::id(device.boot_identity.as_deref())),
            ("sessionReadiness", Fact::literal(device.session_readiness.as_str())),
            ("diagnostic", diagnostic_fact(device.diagnostic.as_ref())),
            ("observedMonotonicNanoseconds", Fact::integer(Some(device.observed_monotonic_nanoseconds))),
        ])
    });
    let not_configured = list.not_configured.iter().map(|setup| {
        Fact::Object(vec![
            ("adapterId", Fact::one_of(Some(&setup.adapter_id), &ADAPTER_IDS)),
            ("platform", Fact::literal(setup.platform.as_str())),
            ("reason", Fact::literal(setup.reason.as_str())),
        ])
    });
    Fact::Object(vec![
        ("devices", Fact::List(devices.collect())),
        ("diagnostics", Fact::List(list.diagnostics.iter().map(|d| diagnostic_fact(Some(d))).collect())),
        ("notConfigured", Fact::List(not_configured.collect())),
        ("configurationRequired", Fact::Flag(list.configuration_required)),
        ("metadata", metadata_fact(&list.metadata)),
    ])
}

/// The registry's numbers and ids; never its URL, host or token path.
fn registry_fact(document: &Value) -> Fact {
    let time = |key: &str| {
        if let Some(seconds) = number(document, key) {
            return Fact::Number(seconds);
        }
        // The daemon writes its dates as ISO 8601: kept as a number, never as the text. Whole
        // seconds only.
        text(document, key)
            .filter(|text| !text.contains('.'))
            .and_then(|text| OffsetDateTime::parse(text, &Rfc3339).ok())
            .map_or(Fact::Absent, |date| Fact::Number(date.unix_timestamp()))
    };
    let protocol = document.get("protocolVersion").map_or(Fact::Absent, |version| {
        Fact::Object(vec![
            ("major", Fact::integer(number(version, "major"))),
            ("minor", Fact::integer(number(version, "minor"))),
        ])
    });
    Fact::Object(vec![
        ("schemaVersion", Fact::integer(number(document, "schemaVersion"))),
        ("pid", Fact::integer(number(document, "pid"))),
        ("protocolVersion", protocol),
        ("daemonBootId", Fact::id(text(document, "daemonBootId"))),
        ("buildIdentity", Fact::id(text(document, "buildIdentity"))),
        ("createdAt", time("createdAt")),
        ("readyAt", time("readyAt")),
    ])
}

/// What a Trail `.ips` report says in numbers and closed sets: which process, when, the exception,
/// and the crashed thread as image and offset pairs with the images' UUIDs. Never a symbol, a path,
/// the application specific text, or a thread or queue name. `None` when the report cannot be read
/// as one.
fn crash_fact(file: &Path) -> Option<Fact> {
    let data = match fs::read(file) {
        Ok(data) => data,
        Err(error) => {
            LOG.debug("Crash report unreadable", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    // One header line, then the body.
    let newline = data.iter().position(|byte| *byte == b'\n')?;
    let parsed = serde_json::from_slice::<Value>(&data[..newline])
        .and_then(|header| Ok((header, serde_json::from_slice::<Value>(&data[newline + 1..])?)));
    let (header, body) = match parsed {
        Ok(parsed) => parsed,
        Err(error) => {
            LOG.debug("Crash report is not an .ips pair", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    let process = file.file_name().and_then(|name| crash_process(&name.to_string_lossy())).unwrap_or("other");
    let modified = match fs::metadata(file).and_then(|metadata| metadata.modified()) {
        Ok(modified) => Some(seconds_since_1970(modified)),
        Err(error) => {
            LOG.debug("Crash report date unreadable", &[("error.type", LogValue::error(&error))]);
            None
        }
    };

    let threads = list(&body, "threads");
    let crashed = threads
        .iter()
        .find(|thread| thread.get("triggered").and_then(Value::as_bool) == Some(true))
        .or_else(|| number(&body, "faultingThread").and_then(|index| threads.get(usize::try_from(index).ok()?)));
    let frames = crashed.map_or(&[][..], |thread| list(thread, "frames"));
    let frames = &frames[..frames.len().min(CRASH_FRAME_LIMIT)];
    let images = list(&body, "usedImages");
    let referenced: BTreeSet<i64> = frames.iter().filter_map(|frame| number(frame, "imageIndex")).collect();
    let exception = body.get("exception").unwrap_or(&Value::Null);

    let frames = frames.iter().map(|frame| {
        Fact::Object(vec![
            ("image", Fact::integer(number(frame, "imageIndex"))),
            ("offset", Fact::integer(number(frame, "imageOffset"))),
        ])
    });
    let used = referenced.into_iter().map(|index| {
        let image = usize::try_from(index).ok().and_then(|index| images.get(index));
        Fact::Object(vec![
            ("index", Fact::Number(index)),
            ("uuid", Fact::id(image.and_then(|image| text(image, "uuid")))),
            ("kind", image_kind(image)),
        ])
    });
    Some(Fact::Object(vec![
        ("process", Fact::literal(process)),
        ("modifiedAt", Fact::integer(modified)),
        ("bugType", Fact::version(text(&header, "bug_type").or_else(|| text(&body, "bug_type")))),
        ("exceptionType", Fact::one_of(text(exception, "type"), &EXCEPTION_TYPES)),
        ("signal", Fact::one_of(text(exception, "signal"), &SIGNALS)),
        ("frames", Fact::List(frames.collect())),
        ("images", Fact::List(used.collect())),
    ]))
}

fn image_kind(image: Option<&Value>) -> Fact {
    let path = image.and_then(|image| text(image, "path"));
    // An `.ips` path is a Mac's, whatever host reads the report.
    let name = image
        .and_then(|image| text(image, "name"))
        .or_else(|| path.and_then(|path| path.rsplit('/').next()));
    if let Some(trail) = CRASH_PROCESSES.into_iter().find(|process| Some(*process) == name) {
        return Fact::literal(trail);
    }
    if path.is_some_and(|path| path.starts_with("/usr/lib/") || path.starts_with("/System/")) {
        return Fact::literal("system");
    }
    Fact::literal("other")
}
