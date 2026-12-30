//! What is missing between "Xcode installed" and "an iPhone in the list".

use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::time::Duration;

use serde::de::DeserializeOwned;
use trail_base::DevicePlatform;
use trail_device::{
    PlatformComponentFact, PlatformDeviceFact, PlatformSetupBlock, PlatformSetupCatalog, PlatformSetupEntry,
    PlatformSetupReason, PlatformSetupRunInput, PlatformSetupStatus, PlatformSetupStep, PlatformSetupStepKind,
    PlatformSetupSystem, PlatformSystemFact, PlatformToolchainFact,
};
use trail_ios_toolchain::{IosSimulatorDiscoveryParser, IosSimulatorToolchain, IosSimulatorToolchainError, LOG};
use trail_logging::LogValue;

use crate::catalog::{all_models, system_named, systems, unique_name};
use crate::download_index::{SimulatorDownloadIndex, SimulatorDownloadable};
use crate::probe_models::{
    Device, DeviceList, DeviceType, DeviceTypeList, DeviceTypeRef, MatchEntry, Runtime, RuntimeImage, RuntimeList,
    RuntimeMatch, default_device_type, device_types_supported_by, numeric_compare, ready_image, runtime_match,
};
use crate::provider::IosPlatformSetupProvider;
use crate::setup_run::default_device_name;
use crate::tool_running::{XcodeToolInvocation, XcodeToolOutput};

/// Peak disk use while installing, in tenths of the download. Measured: an 8.99 GB runtime took
/// 9.5 GB at peak (about 1.06×); 1.1× leaves a margin.
const PEAK_DISK_TENTHS: i64 = 11;
/// Free space that must remain on top of the peak.
const DISK_HEADROOM_BYTES: i64 = 2_000_000_000;
pub(crate) const PROBE_TIMEOUT: Duration = Duration::from_secs(30);

/// Everything one detection reads, gathered once.
struct Facts {
    matched: Option<RuntimeMatch>,
    images: BTreeMap<String, RuntimeImage>,
    runtimes: Option<RuntimeList>,
    types: Option<DeviceTypeList>,
    devices: Option<DeviceList>,
    index: Vec<SimulatorDownloadable>,
}

struct ExistingDevice<'a> {
    device: &'a Device,
    runtime: Option<&'a Runtime>,
    version: String,
    build: Option<String>,
    booted: bool,
    matches_sdk: bool,
}

/// What an add-device plan is made from.
struct Planned<'a> {
    xcode: PlatformToolchainFact,
    system: PlatformSystemFact,
    catalog: PlatformSetupCatalog,
    candidates: Vec<DeviceTypeRef>,
    default_type: Option<(String, String)>,
    facts: &'a Facts,
    catalog_system: Option<PlatformSetupSystem>,
    free: Option<i64>,
}

fn minimum_xcode_version_text() -> String {
    IosSimulatorToolchain::MINIMUM_XCODE_VERSION.to_string()
}

fn entry(status: PlatformSetupStatus, reason: Option<PlatformSetupReason>) -> PlatformSetupEntry {
    let mut entry = PlatformSetupEntry::new(DevicePlatform::Ios, status);
    entry.reason = reason;
    entry
}

fn needs_action(reason: PlatformSetupReason) -> PlatformSetupEntry {
    entry(PlatformSetupStatus::NeedsAction, Some(reason))
}

/// The pieces the entry's own facts already name: Xcode (present when it reports a version) and the
/// target runtime.
fn components(entry: &PlatformSetupEntry) -> Vec<PlatformComponentFact> {
    let version = |text: &str| (!text.is_empty()).then(|| text.to_owned());
    let mut components = Vec::new();
    if let Some(xcode) = &entry.toolchain {
        components.push(PlatformComponentFact {
            distribution: None,
            id: "xcode".to_owned(),
            installed: !xcode.version.is_empty(),
            version: version(&xcode.version),
            path: xcode.path.clone(),
        });
    }
    if let Some(system) = &entry.system {
        components.push(PlatformComponentFact {
            distribution: None,
            id: "runtime".to_owned(),
            installed: system.installed,
            version: version(&system.version),
            path: None,
        });
    }
    components
}

/// Reuses the resolver's evidence.
fn entry_for_toolchain_failure(error: &IosSimulatorToolchainError) -> PlatformSetupEntry {
    use IosSimulatorToolchainError as Error;
    let xcode = |version: &str, path: Option<String>| {
        let mut fact = PlatformToolchainFact::new("Xcode", version, path);
        fact.minimum_version = Some(minimum_xcode_version_text());
        fact
    };
    match error {
        Error::DeveloperDirectoryUnavailable | Error::NotAnXcodeInstallation { .. } => {
            let mut entry = needs_action(PlatformSetupReason::XcodeNotInstalled);
            entry.toolchain = Some(xcode("", None));
            entry
        }
        Error::XcodeTooOld { version, developer_directory } => {
            let mut entry = needs_action(PlatformSetupReason::XcodeUnsupported);
            entry.toolchain = Some(xcode(version, Some(developer_directory.display().to_string())));
            entry
        }
        Error::MacOsTooOld { .. } => {
            entry(PlatformSetupStatus::Unsupported, Some(PlatformSetupReason::MacOsUnsupported))
        }
        Error::XcodeVersionUnreadable { .. }
        | Error::SimulatorKitMissing { .. }
        | Error::FrameworkLoadFailed { .. } => {
            // Present but unusable: the adapter keeps this "configured" so its own failure surfaces.
            // Setup cannot proceed without a toolchain, so it reports unsupported.
            LOG.debug("Xcode is present but unusable for setup", &[("reason", LogValue::private(error.reason()))]);
            entry(PlatformSetupStatus::Unsupported, Some(PlatformSetupReason::XcodeUnsupported))
        }
    }
}

/// Any available iOS simulator on the Mac, preferring a booted device, then the runtime that matches
/// Xcode's SDK, then the newest iOS version.
fn existing_device<'a>(facts: &'a Facts, installed: &'a [Runtime]) -> Option<ExistingDevice<'a>> {
    let by_runtime = &facts.devices.as_ref()?.devices;
    let mut runtime_by_id: HashMap<&str, &Runtime> = HashMap::new();
    for runtime in installed {
        if let Some(id) = runtime.identifier.as_deref() {
            runtime_by_id.entry(id).or_insert(runtime);
        }
    }
    let mut image_by_id: HashMap<&str, &RuntimeImage> = HashMap::new();
    for image in facts.images.values().filter(|image| image.is_ready_simulator()) {
        if let Some(id) = image.runtime_identifier.as_deref() {
            image_by_id.entry(id).or_insert(image);
        }
    }
    let matched_build = facts.matched.as_ref().map(|matched| matched.build.as_str());

    let mut best: Option<ExistingDevice<'a>> = None;
    for (runtime_id, devices) in by_runtime.iter().rev() {
        if !runtime_id.starts_with("com.apple.CoreSimulator.SimRuntime.iOS-") {
            continue;
        }
        let runtime = runtime_by_id.get(runtime_id.as_str()).copied();
        if runtime.is_some_and(|runtime| !runtime.is_usable()) {
            continue;
        }
        let image = image_by_id.get(runtime_id.as_str()).copied();
        if facts.runtimes.is_some() && runtime.is_none() && image.is_none() {
            continue;
        }
        let version = runtime
            .and_then(|runtime| runtime.version.clone())
            .or_else(|| image.and_then(|image| image.version.clone()))
            .or_else(|| IosSimulatorDiscoveryParser::version_text(runtime_id))
            .unwrap_or_default();
        let build = runtime
            .and_then(|runtime| runtime.buildversion.clone())
            .or_else(|| image.and_then(|image| image.build.clone()));
        let matches_sdk = matched_build.is_some() && build.as_deref() == matched_build;
        let Some(device) = preferred(devices) else { continue };
        let booted = device.state.as_deref() == Some("Booted");
        let candidate = ExistingDevice { device, runtime, version, build, booted, matches_sdk };
        let better = best.as_ref().is_none_or(|current| {
            if candidate.booted != current.booted {
                candidate.booted
            } else if candidate.matches_sdk != current.matches_sdk {
                candidate.matches_sdk
            } else {
                numeric_compare(&candidate.version, &current.version).is_gt()
            }
        });
        if better {
            best = Some(candidate);
        }
    }
    best
}

/// The booted one of the available simulators, else the first of them.
fn preferred(devices: &[Device]) -> Option<&Device> {
    let available = || devices.iter().filter(|device| device.is_available != Some(false));
    available().find(|device| device.state.as_deref() == Some("Booted")).or_else(|| available().next())
}

/// Disk preflight: `peak = fileSize × 1.1 + headroom`; blocked when free space is short.
fn download_step(size: Option<i64>, free: Option<i64>, unsupported: Option<PlatformSetupReason>) -> PlatformSetupStep {
    let mut step = PlatformSetupStep::new(PlatformSetupStepKind::Download);
    step.blocked_by = unsupported.map(|reason| PlatformSetupBlock::Toolchain { reason });
    let Some(size) = size else { return step };
    let peak = size.saturating_mul(PEAK_DISK_TENTHS) / 10 + DISK_HEADROOM_BYTES;
    if step.blocked_by.is_none()
        && let Some(free_bytes) = free.filter(|free| *free < peak)
    {
        step.blocked_by = Some(PlatformSetupBlock::InsufficientDisk { need_bytes: peak, free_bytes });
    }
    step.download_bytes = Some(size);
    step.peak_disk_bytes = Some(peak);
    step
}

fn device_fact(device: &Device) -> PlatformDeviceFact {
    PlatformDeviceFact {
        name: device.name.clone().unwrap_or_default(),
        model_id: device.device_type_identifier.clone(),
        exists: true,
    }
}

/// "One more device" of a model and a system, whatever the platform's own state: download and install
/// the runtime when it is not there, then always create the device. The name is the requested one or
/// the model's, made unique among the Mac's simulators.
fn add_device_entry(requested: &PlatformSetupRunInput, planned: Planned<'_>) -> PlatformSetupEntry {
    let default_id = planned.default_type.as_ref().map(|kind| kind.1.clone());
    let model_id = requested.device_type_id.clone().or(default_id);
    let model_name = planned
        .candidates
        .iter()
        .find(|candidate| candidate.identifier == model_id)
        .and_then(|candidate| candidate.name.clone())
        .or_else(|| match requested.device_type_id {
            None => planned.default_type.as_ref().map(|kind| kind.0.clone()),
            Some(_) => None,
        })
        .or_else(|| model_id.as_deref().map(default_device_name));
    let taken: BTreeSet<&str> = planned
        .facts
        .devices
        .iter()
        .flat_map(|list| list.devices.values().flatten())
        .filter_map(|device| device.name.as_deref())
        .collect();
    let wanted = requested.device_name.clone().or(model_name).unwrap_or_else(|| "iPhone".to_owned());
    let device = PlatformDeviceFact { name: unique_name(&wanted, &taken), model_id, exists: false };

    let installed = planned.system.installed;
    let mut plan = Vec::new();
    if !installed {
        let build = planned.system.build.as_deref().unwrap_or("");
        let downloadable = SimulatorDownloadIndex::pick(build, &planned.facts.index);
        plan.push(download_step(
            downloadable.map(|found| found.file_size),
            planned.free,
            planned.catalog_system.and_then(|system| system.unsupported_reason),
        ));
        plan.push(PlatformSetupStep::new(PlatformSetupStepKind::Install));
    }
    plan.push(PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice));
    let mut entry =
        needs_action(if installed { PlatformSetupReason::DeviceMissing } else { PlatformSetupReason::RuntimeMissing });
    entry.toolchain = Some(planned.xcode);
    entry.system = Some(planned.system);
    entry.device = Some(device);
    entry.plan = plan;
    entry.catalog = Some(planned.catalog);
    entry
}

impl IosPlatformSetupProvider {
    pub(crate) async fn detect_entry(&self, requested: &PlatformSetupRunInput) -> PlatformSetupEntry {
        let mut entry = match self.resolve_toolchain().await {
            Some(Ok(resolved)) => self.detect_with(&resolved, requested).await,
            Some(Err(error)) => entry_for_toolchain_failure(&error),
            // The lookup did not finish, so nothing is known of the toolchain.
            None => entry(PlatformSetupStatus::Checking, None),
        };
        entry.components = components(&entry);
        entry
    }

    async fn detect_with(
        &self,
        resolved: &IosSimulatorToolchain,
        requested: &PlatformSetupRunInput,
    ) -> PlatformSetupEntry {
        let developer_directory = resolved.developer_directory.display().to_string();
        let mut xcode = PlatformToolchainFact::new("Xcode", &resolved.xcode_version, Some(developer_directory.clone()));
        xcode.minimum_version = Some(minimum_xcode_version_text());
        let free = self.free_bytes().await;

        // The facts are independent: ask for all of them at once.
        let directory = developer_directory.as_str();
        let (matches, images, runtimes, types, devices, index) = tokio::join!(
            self.probe::<BTreeMap<String, MatchEntry>>(&["simctl", "runtime", "match", "list", "-j"], directory),
            self.probe::<BTreeMap<String, RuntimeImage>>(&["simctl", "runtime", "list", "-j"], directory),
            self.probe::<RuntimeList>(&["simctl", "list", "-j", "runtimes"], directory),
            self.probe::<DeviceTypeList>(&["simctl", "list", "-j", "devicetypes"], directory),
            self.probe::<DeviceList>(&["simctl", "list", "-j", "devices"], directory),
            self.parts.index.entries(),
        );
        let facts = Facts {
            matched: matches.as_ref().and_then(runtime_match),
            images: images.unwrap_or_default(),
            runtimes,
            types,
            devices,
            index,
        };

        let installed_runtimes = facts.runtimes.as_ref().map(|list| list.runtimes.as_slice()).unwrap_or_default();
        let matched = facts.matched.as_ref();
        let types = facts.types.as_ref();
        let systems = systems(installed_runtimes, &facts.index, matched, types);

        // Default detection is ready as soon as any available iOS simulator exists, whatever iOS
        // runtime it runs on. Explicit requests (a build, version, model or name) plan for that
        // combination instead.
        if !requested.is_add_device_request()
            && requested.build.is_none()
            && let Some(existing) = existing_device(&facts, installed_runtimes)
        {
            let matched_runtime = matched.and_then(|matched| {
                installed_runtimes
                    .iter()
                    .find(|runtime| runtime.buildversion.as_deref() == Some(&matched.build) && runtime.is_usable())
            });
            let mut candidates = matched_runtime
                .and_then(|runtime| runtime.supported_device_types.clone())
                .or_else(|| existing.runtime.and_then(|runtime| runtime.supported_device_types.clone()))
                .unwrap_or_default();
            if candidates.is_empty()
                && let Some(types) = types
            {
                let catalog_version =
                    matched.and_then(|matched| matched.sdk_version.as_deref()).unwrap_or(&existing.version);
                candidates = device_types_supported_by(types, catalog_version);
                if candidates.is_empty() {
                    candidates = types.devicetypes.iter().map(DeviceType::reference).collect();
                }
            }
            let mut entry = entry(PlatformSetupStatus::Ready, None);
            entry.toolchain = Some(xcode);
            entry.system = Some(PlatformSystemFact {
                name: "iOS".to_owned(),
                version: existing.version,
                build: existing.build,
                installed: true,
            });
            entry.device = Some(device_fact(existing.device));
            entry.catalog = Some(PlatformSetupCatalog { models: all_models(types, &candidates), systems });
            return entry;
        }

        // The build this plan is about: asked for (a build, or a version of the catalog), else the
        // one the SDK matches.
        let mut target_build = matched.map(|matched| matched.build.clone());
        let mut unresolved_request = false;
        if let Some(build) = &requested.build {
            target_build = Some(build.clone());
        } else if let Some(text) = &requested.system_version {
            match system_named(text, &systems).and_then(|system| system.build.clone()) {
                Some(build) => target_build = Some(build),
                None => {
                    LOG.debug(
                        "The requested iOS version is in neither the installed runtimes nor the index",
                        &[("version", LogValue::private(text))],
                    );
                    unresolved_request = true;
                }
            }
        }

        let Some(build) = target_build.filter(|_| !unresolved_request) else {
            if !unresolved_request {
                LOG.debug("No iphoneos runtime build matched the SDK; assuming the runtime is missing.", &[]);
            }
            let mut entry = needs_action(PlatformSetupReason::RuntimeMissing);
            entry.toolchain = Some(xcode);
            // A request the catalog cannot place has no plan: the service answers "nothing to set
            // up" with this entry's status and reason.
            if !unresolved_request {
                entry.plan = [
                    PlatformSetupStepKind::Download,
                    PlatformSetupStepKind::Install,
                    PlatformSetupStepKind::CreateDevice,
                ]
                .map(PlatformSetupStep::new)
                .to_vec();
            }
            entry.catalog = Some(PlatformSetupCatalog { models: all_models(types, &[]), systems });
            return entry;
        };

        let image = ready_image(&facts.images, &build);
        let runtime = installed_runtimes
            .iter()
            .find(|runtime| runtime.buildversion.as_deref() == Some(&build) && runtime.is_usable());
        let installed = image.is_some();
        let catalog_system = systems.iter().find(|system| system.build.as_deref() == Some(&build)).cloned();
        let version = runtime
            .and_then(|runtime| runtime.version.clone())
            .or_else(|| image.and_then(|image| image.version.clone()))
            .or_else(|| catalog_system.as_ref().map(|system| system.version.clone()))
            .or_else(|| matched.filter(|matched| matched.build == build)?.sdk_version.clone())
            .unwrap_or_default();

        // Device types the runtime supports: its own list when installed, else the host's list
        // filtered by the runtime version.
        let mut candidates = runtime.and_then(|runtime| runtime.supported_device_types.clone()).unwrap_or_default();
        if candidates.is_empty()
            && let Some(types) = types
        {
            candidates = device_types_supported_by(types, &version);
        }
        let system = PlatformSystemFact { name: "iOS".to_owned(), version, build: Some(build.clone()), installed };
        let catalog = PlatformSetupCatalog { models: all_models(types, &candidates), systems };
        let default_type = default_device_type(&candidates);
        let planned_device = default_type.as_ref().map(|(name, identifier)| PlatformDeviceFact {
            name: name.clone(),
            model_id: Some(identifier.clone()),
            exists: false,
        });

        if requested.is_add_device_request() {
            let planned =
                Planned { xcode, system, catalog, candidates, default_type, facts: &facts, catalog_system, free };
            return add_device_entry(requested, planned);
        }

        let runtime_id = runtime
            .and_then(|runtime| runtime.identifier.clone())
            .or_else(|| image.and_then(|image| image.runtime_identifier.clone()));
        let existing = runtime_id.and_then(|id| facts.devices.as_ref()?.devices.get(&id)).and_then(|d| preferred(d));

        let mut entry = if !installed {
            let downloadable = SimulatorDownloadIndex::pick(&build, &facts.index);
            let mut entry = needs_action(PlatformSetupReason::RuntimeMissing);
            entry.device = planned_device;
            entry.plan = vec![
                download_step(
                    downloadable.map(|found| found.file_size),
                    free,
                    catalog_system.and_then(|system| system.unsupported_reason),
                ),
                PlatformSetupStep::new(PlatformSetupStepKind::Install),
                PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice),
            ];
            entry
        } else if let Some(device) = existing {
            let mut entry = entry(PlatformSetupStatus::Ready, None);
            entry.device = Some(device_fact(device));
            entry
        } else {
            let mut entry = needs_action(PlatformSetupReason::DeviceMissing);
            entry.device = planned_device;
            entry.plan = vec![PlatformSetupStep::new(PlatformSetupStepKind::CreateDevice)];
            entry
        };
        entry.toolchain = Some(xcode);
        entry.system = Some(system);
        entry.catalog = Some(catalog);
        entry
    }

    async fn free_bytes(&self) -> Option<i64> {
        let disk = self.parts.disk.clone();
        tokio::task::spawn_blocking(move || disk.read())
            .await
            .inspect_err(|error| LOG.debug("Reading the free disk space failed", &[("error", LogValue::error(error))]))
            .ok()?
            .map(|space| space.free_bytes)
    }

    /// Runs `xcrun <arguments>`. A run that did not happen is logged and answers `None`.
    pub(crate) async fn xcrun(&self, arguments: &[&str], developer_directory: &str) -> Option<XcodeToolOutput> {
        let invocation = XcodeToolInvocation {
            executable: "xcrun".to_owned(),
            arguments: arguments.iter().map(|argument| (*argument).to_owned()).collect(),
            developer_directory: developer_directory.to_owned(),
        };
        self.parts
            .runner
            .run(invocation, PROBE_TIMEOUT)
            .await
            .inspect_err(|error| {
                LOG.debug(
                    "xcrun did not run",
                    &[("arguments", LogValue::private(arguments.join(" "))), ("error", LogValue::error(error))],
                );
            })
            .ok()
    }

    /// Runs `xcrun <arguments>` and decodes its JSON. A failure is logged and answers `None`: one
    /// missing fact must not fail the whole detection.
    pub(crate) async fn probe<T: DeserializeOwned>(&self, arguments: &[&str], developer_directory: &str) -> Option<T> {
        let output = self.xcrun(arguments, developer_directory).await?;
        if !output.succeeded() {
            let code = output.exit_code.map_or_else(|| "by signal".to_owned(), |code| code.to_string());
            LOG.debug(
                "xcrun failed",
                &[
                    ("arguments", LogValue::private(arguments.join(" "))),
                    ("exit", LogValue::private(code)),
                    ("error", LogValue::private(crate::setup_run::suffix(&output.standard_error, 300))),
                ],
            );
            return None;
        }
        serde_json::from_str(&output.standard_output)
            .inspect_err(|error| {
                LOG.debug(
                    "xcrun printed JSON Trail could not read",
                    &[("arguments", LogValue::private(arguments.join(" "))), ("error", LogValue::error(error))],
                );
            })
            .ok()
    }
}
