//! The English text of `trail setup`: one pure function per thing the command prints, fed by the
//! daemon's `TrailPlatformSetupSnapshot` (the same document as the Desktop row and the MCP `setup`
//! tool). Raw installer codes never reach this text; they go to the daemon's debug log.

use trail_base::this_host;
use trail_client_models::{
    DevicePlatform, TrailPlatformSetupBlock, TrailPlatformSetupEntry, TrailPlatformSetupFailureClass,
    TrailPlatformSetupJob, TrailPlatformSetupOutcome, TrailPlatformSetupPhase, TrailPlatformSetupReason,
    TrailPlatformSetupSnapshot, TrailPlatformSetupStatus, TrailPlatformSetupStep, TrailPlatformSetupStepKind,
};

pub(crate) const XCODE_FALLBACK: &str = "You can also get it in Xcode › Settings › Components.";
/// The components of an iPhone's setup on Windows.
const APPLE_USB_SERVICE: &str = "apple-usb-service";
const APPLE_USB_DRIVER: &str = "apple-usb-driver";

/// `8.3 GB`, `12 GB`, `512 MB`: decimal units, one decimal only below 10, as Apple sizes downloads.
pub(crate) fn bytes(value: i64) -> String {
    let gigabytes = value as f64 / 1_000_000_000.0;
    if gigabytes >= 1.0 {
        return format!("{} GB", trimmed(gigabytes));
    }
    let megabytes = value as f64 / 1_000_000.0;
    if megabytes >= 1.0 {
        return format!("{} MB", megabytes.round() as i64);
    }
    format!("{} bytes", value.max(0))
}

fn trimmed(gigabytes: f64) -> String {
    if gigabytes >= 10.0 {
        return (gigabytes.round() as i64).to_string();
    }
    let text = format!("{gigabytes:.1}");
    text.strip_suffix(".0").map_or_else(|| text.clone(), str::to_owned)
}

/// `6 min`, `1 h 10 min`, `under a minute`; `None` when no steady rate is known yet.
pub(crate) fn eta(job: &TrailPlatformSetupJob) -> Option<String> {
    let rate = job.bytes_per_second.filter(|rate| *rate > 0.0)?;
    let (total, done) = (job.bytes_total?, job.bytes_done?);
    let seconds = ((total - done) as f64 / rate).max(0.0);
    if seconds < 60.0 {
        return Some("under a minute".to_owned());
    }
    let minutes = ((seconds / 60.0).round() as i64).max(1);
    if minutes < 60 {
        return Some(format!("{minutes} min"));
    }
    let remainder = minutes % 60;
    Some(if remainder == 0 { format!("{} h", minutes / 60) } else { format!("{} h {remainder} min", minutes / 60) })
}

pub(crate) fn platform_name(platform: DevicePlatform) -> &'static str {
    match platform {
        DevicePlatform::Ios => "iOS",
        DevicePlatform::Android => "Android",
    }
}

pub(crate) fn failure_phrase(platform: DevicePlatform, failure: TrailPlatformSetupFailureClass) -> &'static str {
    match failure {
        TrailPlatformSetupFailureClass::Server if platform == DevicePlatform::Android => {
            "The download server returned an error."
        }
        TrailPlatformSetupFailureClass::Timeout if platform == DevicePlatform::Android => {
            "The download server didn't respond."
        }
        TrailPlatformSetupFailureClass::Network => "The download stopped: the connection dropped.",
        TrailPlatformSetupFailureClass::Server => "Apple's server returned an error.",
        TrailPlatformSetupFailureClass::Timeout => "Apple's server didn't respond.",
        TrailPlatformSetupFailureClass::Disk => "Not enough space to install.",
        TrailPlatformSetupFailureClass::Tool => "The installer reported an error.",
        TrailPlatformSetupFailureClass::Integrity => "The download didn't match its checksum or signature.",
        TrailPlatformSetupFailureClass::InUse => {
            "App instances are open. Discard them with `trail instance discard`, then try again."
        }
        TrailPlatformSetupFailureClass::Unknown => "Something went wrong.",
    }
}

/// The progress text of a running job: the `downloading` line is `3.2 of 8.3 GB · 6 min`.
pub(crate) fn progress(job: &TrailPlatformSetupJob, entry: Option<&TrailPlatformSetupEntry>) -> String {
    if job.steps == [TrailPlatformSetupStepKind::Remove] && job.phase != TrailPlatformSetupPhase::Cancelling {
        return "Removing component…".to_owned();
    }
    match job.phase {
        TrailPlatformSetupPhase::Preparing if job.platform == DevicePlatform::Android || job.component.is_some() => {
            "Preparing…".to_owned()
        }
        TrailPlatformSetupPhase::Preparing => "Contacting Apple…".to_owned(),
        TrailPlatformSetupPhase::Downloading => {
            let Some(done) = job.bytes_done else { return "Downloading…".to_owned() };
            let size = match job.bytes_total.filter(|total| *total > 0) {
                Some(total) => format!("{} of {}", bytes_without_unit_if_shared(done, total), bytes(total)),
                None => bytes(done),
            };
            format!("{size} · {}", eta(job).unwrap_or_else(|| "Estimating…".to_owned()))
        }
        TrailPlatformSetupPhase::WaitingNetwork => "Waiting for network.".to_owned(),
        TrailPlatformSetupPhase::Stalled => "Taking longer than usual.".to_owned(),
        TrailPlatformSetupPhase::Installing if entry.is_some_and(sets_up_a_real_iphone) => {
            "Installing… Windows may ask for an administrator.".to_owned()
        }
        TrailPlatformSetupPhase::Installing => "Installing…".to_owned(),
        TrailPlatformSetupPhase::Creating => {
            let device = entry.and_then(|entry| entry.device.as_ref()).map(|device| device.name.as_str());
            format!("Creating {}…", device.unwrap_or("the simulator"))
        }
        TrailPlatformSetupPhase::Cancelling => "Cancelling…".to_owned(),
    }
}

/// `3.2` when both sides are in the same unit (so the line reads `3.2 of 8.3 GB`), else the full
/// text.
fn bytes_without_unit_if_shared(done: i64, total: i64) -> String {
    let done_text = bytes(done);
    let total_text = bytes(total);
    total_text
        .rsplit(' ')
        .next()
        .and_then(|unit| done_text.strip_suffix(&format!(" {unit}")))
        .map_or_else(|| done_text.clone(), str::to_owned)
}

/// Whether iOS here is an iPhone on a cable (Windows), not a simulator.
fn sets_up_a_real_iphone(entry: &TrailPlatformSetupEntry) -> bool {
    entry.components.iter().any(|component| component.id == APPLE_USB_SERVICE)
}

/// The service runs; what is left is the person's to do.
fn real_iphone_ready(entry: &TrailPlatformSetupEntry) -> &'static str {
    match entry.components.iter().find(|component| component.id == APPLE_USB_DRIVER).map(|driver| driver.installed) {
        // Seen through Apple's driver already.
        Some(true) => "Apple's USB service is ready.",
        Some(false) => {
            "Apple's USB service is ready, but Windows is not using Apple's driver for the iPhone yet. Let Windows Update finish, then unplug the iPhone and plug it in again."
        }
        None => "Apple's USB service is ready. Plug in the iPhone, unlock it and tap Trust.",
    }
}

/// A failure, with the other way to get a Simulator runtime once it happened twice.
fn failure_text(
    failure: TrailPlatformSetupFailureClass,
    job: &TrailPlatformSetupJob,
    entry: Option<&TrailPlatformSetupEntry>,
) -> String {
    if job.component.is_some() {
        // Not a download of Apple's, and nothing Xcode can replace.
        return failure_phrase(DevicePlatform::Android, failure).to_owned();
    }
    let phrase = failure_phrase(job.platform, failure);
    if job.platform == DevicePlatform::Ios && job.consecutive_failures >= 2 && !entry.is_some_and(sets_up_a_real_iphone)
    {
        return format!("{phrase} {XCODE_FALLBACK}");
    }
    phrase.to_owned()
}

/// The job that sets up the platform itself; an optional component's job belongs to its own line.
fn platform_job(entry: &TrailPlatformSetupEntry) -> Option<&TrailPlatformSetupJob> {
    entry.job.as_ref().filter(|job| job.component.is_none())
}

/// What the component's job says: its progress, or why it did not end well. `None` leaves the facts to speak.
fn component_job_text(entry: &TrailPlatformSetupEntry, component: &str) -> Option<String> {
    let job = entry.job.as_ref().filter(|job| job.component.as_deref() == Some(component))?;
    match job.outcome {
        None => Some(progress(job, Some(entry))),
        Some(TrailPlatformSetupOutcome::Failed { class }) => Some(failure_text(class, job, Some(entry))),
        Some(_) => None,
    }
}

/// The state of one platform as a single sentence (no platform name).
pub(crate) fn state(entry: &TrailPlatformSetupEntry) -> String {
    if let Some(job) = platform_job(entry) {
        match job.outcome {
            None => return progress(job, Some(entry)),
            Some(TrailPlatformSetupOutcome::Failed { class }) => return failure_text(class, job, Some(entry)),
            Some(TrailPlatformSetupOutcome::Interrupted {}) => {
                return "Stopped when Trail quit. Starts over.".to_owned();
            }
            Some(TrailPlatformSetupOutcome::Succeeded {} | TrailPlatformSetupOutcome::Cancelled {}) => {}
        }
    }
    state_from_status(entry)
}

fn state_from_status(entry: &TrailPlatformSetupEntry) -> String {
    let toolchain = entry.toolchain.as_ref().map(|toolchain| format!("{} {}", toolchain.name, toolchain.version));
    match entry.status {
        TrailPlatformSetupStatus::Checking => "Checking…".to_owned(),
        TrailPlatformSetupStatus::Ready if sets_up_a_real_iphone(entry) => real_iphone_ready(entry).to_owned(),
        TrailPlatformSetupStatus::Ready => {
            let mut parts = Vec::new();
            parts.extend(toolchain);
            let device = entry.device.as_ref().map(|device| device.name.clone());
            let system = entry.system.as_ref().map(|system| format!("{} {}", system.name, system.version));
            match (device, system) {
                (Some(device), Some(system)) => parts.push(format!("{device}, {system}")),
                (Some(only), None) | (None, Some(only)) => parts.push(only),
                (None, None) => {}
            }
            if parts.is_empty() { "Ready.".to_owned() } else { parts.join(" · ") }
        }
        TrailPlatformSetupStatus::Unsupported | TrailPlatformSetupStatus::NeedsAction => reason_text(entry, toolchain),
    }
}

fn reason_text(entry: &TrailPlatformSetupEntry, toolchain: Option<String>) -> String {
    let system = entry.system.as_ref().map(|system| format!("{} {}", system.name, system.version));
    let joined = |parts: [Option<String>; 2]| parts.into_iter().flatten().collect::<Vec<_>>().join(" · ");
    match entry.reason {
        Some(TrailPlatformSetupReason::XcodeNotInstalled) => "Needs Xcode from the App Store.".to_owned(),
        Some(TrailPlatformSetupReason::XcodeUnsupported) => toolchain.map_or_else(
            || "Trail needs Xcode 27.".to_owned(),
            |found| format!("{found} found. Trail needs Xcode 27."),
        ),
        Some(TrailPlatformSetupReason::XcodeNeedsFirstLaunch) => toolchain.map_or_else(
            || "Xcode needs to finish its setup.".to_owned(),
            |found| format!("{found} needs to finish its setup."),
        ),
        Some(TrailPlatformSetupReason::MacOsUnsupported) => {
            "This macOS version can't run the Xcode Trail needs.".to_owned()
        }
        Some(TrailPlatformSetupReason::AppleUsbServiceMissing) => {
            "Needs Apple's USB service to reach an iPhone.".to_owned()
        }
        Some(TrailPlatformSetupReason::AppleUsbServiceStopped) => {
            "Apple's USB service is stopped. Trail needs it to reach an iPhone.".to_owned()
        }
        Some(TrailPlatformSetupReason::AdministratorUnreachable) => {
            "Needs an administrator, but Windows has no desktop to ask on.".to_owned()
        }
        Some(TrailPlatformSetupReason::ToolsMissing) => "Needs the Android tools.".to_owned(),
        Some(TrailPlatformSetupReason::ToolsOutdated) => "The Android tools need an update.".to_owned(),
        Some(TrailPlatformSetupReason::RuntimeMissing) => {
            if let Some((need, free)) = disk_shortage(&entry.plan) {
                return format!("Needs {} free during install. {} free.", bytes(need), bytes(free));
            }
            let simulator = if entry.platform == DevicePlatform::Ios { "Simulator " } else { "" };
            let missing = system.map_or_else(
                || "Runtime not installed".to_owned(),
                |system| format!("{system} {simulator}not installed"),
            );
            joined([toolchain, Some(missing)])
        }
        Some(TrailPlatformSetupReason::DeviceMissing) => {
            let creates = entry.device.as_ref().map_or_else(
                || "Creates a simulator".to_owned(),
                |device| format!("Creates {} {}", article(&device.name), device.name),
            );
            joined([system, Some(creates)])
        }
        None if entry.status == TrailPlatformSetupStatus::Unsupported => {
            concat!("Not supported on ", this_host!(), ".").to_owned()
        }
        None => "Needs setup.".to_owned(),
    }
}

/// `an iPhone 17 Pro`, `a Pixel 9`.
fn article(name: &str) -> &'static str {
    match name.chars().next().and_then(|first| first.to_lowercase().next()) {
        Some(first) if "aeiou".contains(first) => "an",
        _ => "a",
    }
}

fn disk_shortage(plan: &[TrailPlatformSetupStep]) -> Option<(i64, i64)> {
    plan.iter().find_map(|step| match step.blocked_by {
        Some(TrailPlatformSetupBlock::InsufficientDisk { need_bytes, free_bytes }) => Some((need_bytes, free_bytes)),
        _ => None,
    })
}

/// The licenses still to accept, by id.
pub(crate) fn pending_licenses(entry: &TrailPlatformSetupEntry) -> Vec<String> {
    entry.licenses.iter().filter(|license| !license.accepted).map(|license| license.id.clone()).collect()
}

/// `trail setup`: one line per platform, the plan size when something would be downloaded, and the
/// free disk space.
pub(crate) fn lines(snapshot: &TrailPlatformSetupSnapshot) -> Vec<String> {
    let mut lines: Vec<String> = snapshot
        .platforms
        .iter()
        .map(|entry| {
            let mut line = format!("{:<8}{}", platform_name(entry.platform), state(entry));
            if platform_job(entry).is_none()
                && let Some(size) = plan_size_text(&entry.plan)
            {
                line.push_str(&format!(" ({size})"));
            }
            line
        })
        .collect();
    for entry in &snapshot.platforms {
        let pending = pending_licenses(entry);
        if platform_job(entry).is_none() && !pending.is_empty() {
            lines.push(format!(
                "{} licenses to accept: {} (read with `trail setup license {} <id>`)",
                platform_name(entry.platform),
                pending.join(", "),
                entry.platform.as_str()
            ));
        }
    }
    for entry in &snapshot.platforms {
        lines.extend(component_lines(entry));
    }
    lines.push(format!("Free disk space: {} on {}", bytes(snapshot.disk.free_bytes), snapshot.disk.volume));
    lines
}

/// One line per piece of the platform: `Android platform-tools  37.0.1 · /opt/homebrew/bin/adb`,
/// or `Android emulator  not installed`. Empty while the platform reports no components.
pub(crate) fn component_lines(entry: &TrailPlatformSetupEntry) -> Vec<String> {
    let name = platform_name(entry.platform);
    entry
        .components
        .iter()
        .map(|component| {
            let label = format!("{name} {}", component.id);
            let installed = if component.installed {
                let facts: Vec<&str> =
                    [&component.version, &component.path].into_iter().filter_map(|fact| fact.as_deref()).collect();
                if facts.is_empty() { "installed".to_owned() } else { facts.join(" · ") }
            } else {
                // A copy Trail cannot use: an older version, or this one with something missing.
                match (&component.version, &component.distribution) {
                    (Some(version), Some(package)) if *version == package.version => {
                        format!("{version} is damaged, install it again")
                    }
                    (Some(version), Some(_)) => format!("{version} is out of date, install the new version"),
                    _ => "not installed".to_owned(),
                }
            };
            let mut line = format!("{label}  {installed}");
            if let Some(job) = component_job_text(entry, &component.id) {
                line.push_str(&format!(" · {job}"));
            }
            if let Some(package) = &component.distribution {
                if package.managed {
                    line.push_str(" · managed by Trail");
                }
                if !component.installed || component.version.as_ref() != Some(&package.version) {
                    line.push_str(&format!(
                        " · {} ({} download) from {} · read with `trail setup license {} {}`",
                        package.version,
                        bytes(package.download_bytes),
                        package.source,
                        entry.platform.as_str(),
                        package.license_id,
                    ));
                }
            }
            line
        })
        .collect()
}

/// `trail setup catalog <platform>`: the models, then the systems with what each needs.
pub(crate) fn catalog_lines(entry: &TrailPlatformSetupEntry) -> Vec<String> {
    let name = platform_name(entry.platform);
    let Some(catalog) = &entry.catalog else {
        return vec![format!("No {name} catalog yet: {}", state(entry))];
    };
    let mut lines = vec![format!("{name} models (--model):")];
    lines.extend(catalog.models.iter().map(|model| format!("  {}  {}", model.id, model.name)));
    let option = if entry.platform == DevicePlatform::Ios { "--build" } else { "--api" };
    lines.push(format!("{name} systems ({option}):"));
    for system in &catalog.systems {
        let mut label = system
            .build
            .as_ref()
            .map_or_else(|| system.version.clone(), |build| format!("{build}  {}", system.version));
        if let Some(ids) = &system.model_ids {
            label.push_str(&format!("  ({} of {} models)", ids.len(), catalog.models.len()));
        }
        lines.push(if system.installed {
            format!("  {label}  installed")
        } else if let Some(reason) = system.unsupported_reason {
            format!("  {label}  unavailable: {}", unsupported_text(reason))
        } else {
            let size = system
                .download_bytes
                .map_or_else(|| "not installed".to_owned(), |size| format!("{} download", bytes(size)));
            format!("  {label}  {size}")
        });
    }
    lines
}

fn unsupported_text(reason: TrailPlatformSetupReason) -> &'static str {
    match reason {
        TrailPlatformSetupReason::XcodeUnsupported => "needs a newer Xcode",
        TrailPlatformSetupReason::ToolsOutdated => "needs newer tools",
        other => other.as_str(),
    }
}

/// `8.3 GB download, 12 GB free needed at peak`; `None` when the plan downloads nothing.
pub(crate) fn plan_size_text(plan: &[TrailPlatformSetupStep]) -> Option<String> {
    let download: i64 = plan.iter().filter_map(|step| step.download_bytes).sum();
    if download <= 0 {
        return None;
    }
    let mut text = format!("{} download", bytes(download));
    if let Some(peak) = plan.iter().filter_map(|step| step.peak_disk_bytes).max() {
        text.push_str(&format!(", needs {} free at peak", bytes(peak)));
    }
    Some(text)
}

/// Said as the setup ends: the service does not notice an iPhone that was there before it.
const REAL_IPHONE_FINISHED: &str = "Apple's USB service is ready. Plug in the iPhone, or unplug it and plug it in again if it already is, then unlock it and tap Trust.";

/// The final sentence of a finished job.
pub(crate) fn finished(
    job: &TrailPlatformSetupJob,
    platform: DevicePlatform,
    entry: Option<&TrailPlatformSetupEntry>,
) -> String {
    match job.outcome {
        Some(TrailPlatformSetupOutcome::Succeeded {}) if entry.is_some_and(sets_up_a_real_iphone) => {
            REAL_IPHONE_FINISHED.to_owned()
        }
        Some(TrailPlatformSetupOutcome::Succeeded {}) => format!("{} is ready.", platform_name(platform)),
        Some(TrailPlatformSetupOutcome::Cancelled {}) => "Cancelled.".to_owned(),
        Some(TrailPlatformSetupOutcome::Failed { class }) => failure_text(class, job, entry),
        Some(TrailPlatformSetupOutcome::Interrupted {}) => "Stopped when Trail quit. Starts over.".to_owned(),
        None => progress(job, entry),
    }
}

/// The final sentence when the daemon already cleared the finished job.
pub(crate) fn finished_ready(platform: DevicePlatform, entry: &TrailPlatformSetupEntry) -> String {
    if sets_up_a_real_iphone(entry) {
        return REAL_IPHONE_FINISHED.to_owned();
    }
    format!("{} is ready.", platform_name(platform))
}

/// The `trail observe platformSetup` / `trail setup watch` line.
pub(crate) fn observe_line(snapshot: &TrailPlatformSetupSnapshot, prefix: &str) -> String {
    let platforms: Vec<String> = snapshot
        .platforms
        .iter()
        .flat_map(|entry| {
            let platform = entry.platform.as_str();
            let component = entry.job.as_ref().and_then(|job| job.component.as_deref());
            let running =
                component.and_then(|id| component_job_text(entry, id).map(|text| format!("{platform} {id}={text}")));
            std::iter::once(format!("{platform}={}", state(entry))).chain(running)
        })
        .collect();
    format!("{prefix} {}; free={}", platforms.join("; "), bytes(snapshot.disk.free_bytes))
}
