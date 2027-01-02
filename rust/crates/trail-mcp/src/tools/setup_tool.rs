//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, refuse};
use crate::values::*;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use serde_json::json;
use trail_api as api;
use trail_base::THIS_HOST;
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    DevicePlatform, TrailPlatformSetupDisk, TrailPlatformSetupEntry, TrailPlatformSetupFailureClass,
    TrailPlatformSetupJob, TrailPlatformSetupLicenseText, TrailPlatformSetupOutcome, TrailPlatformSetupSnapshot,
    TrailPlatformSetupStart, TrailPlatformSetupStatus, TrailPlatformSetupSystem,
};

pub(crate) fn get_platform_setup() -> Tool {
    Tool {
        name: "get_platform_setup".into(),
        title: "Get platform setup".into(),
        description: "Same as `trail setup status|catalog|license|detect`. `status`: what each platform needs before it has a device (state codes, plan, running job, free disk); also how to follow a running job. `catalog` (needs `platform`): the models and systems a new device can be made from (installed, download size, unsupported reason, and per system the `modelIds` it runs: pick the system, then one of its models). `license` (needs `platform`, `id`): the text of a license listed in `status`; show it, and pass the ids the person accepts as `acceptLicenses` to start_platform_setup. `detect` checks the host again now and returns the fresh status. Check a component's `distribution` for its source, download size and licenseID before installing.".into(),
        input_schema: schema::root_object(&[("id", schema::described_string("License id (license).")),("operation", schema::enumeration(&["status","catalog","license","detect"])),("platform", schema::enumeration(&values::<DevicePlatform>()))], &["operation"]),
        annotations: support::read_only_annotations("Get platform setup"),
        output_schema: Some(schema::root_object(&[("confirmationRequired", schema::boolean()),("disk", disk_schema()),("job", job_schema()),("license", schema::object(&[("id", schema::string()),("text", schema::string())], &["id","text"])),("licenseRequired", schema::boolean()),("message", schema::string()),("operation", schema::enumeration(&["status","catalog","license","detect","start","cancel"])),("platforms", platforms_schema()),("started", schema::boolean())], &["operation"])),
        meta: None,
    }
}

pub(crate) fn start_platform_setup() -> Tool {
    Tool {
        name: "start_platform_setup".into(),
        title: "Start platform setup".into(),
        description: "Same as `trail setup start`. Downloads and installs the iOS Simulator runtime and creates a simulator (or the Android system image and AVD) as a daemon job; needs `platform`. It downloads gigabytes, so ask the person first; without `confirm: true` it only returns the plan. It returns at once: follow the job with get_platform_setup (`status`). A second start joins the running job; stop it with cancel_platform_setup. `model`, `systemVersion` and/or `name` add one more device of that combination even when the platform is ready (downloads the system first when it is not installed); `model` is an id from the `catalog` of get_platform_setup (iOS device type, Android profile); iOS picks the system with `build` or `systemVersion` (a catalog version), Android with `systemVersion` (an API level). For a real Android device on a Mac without adb pass `components: [\"platform-tools\"]`: downloads only adb. For app instances alone use `components: [\"app-instance\"]` when status lists a distribution. Show its source and license first. On Windows, `ios` installs or starts Apple's USB service for a real iPhone; Windows may ask the person for an administrator. Licenses listed in `status` need the person's OK: read them with get_platform_setup (`license`) and pass the accepted ids as `acceptLicenses`.".into(),
        input_schema: schema::root_object(&[("acceptLicenses", json!({"description": "License ids the person accepted.","items": schema::string(),"type": "array"})),("build", schema::described_string("Runtime build to install.")),("components", json!({"description": "Set up only `platform-tools` (adb) or `app-instance` (app instances). Omit model, systemVersion, build and name.","items": schema::enumeration(&["platform-tools","app-instance"]),"type": "array"})),("confirm", schema::described_boolean("The person agreed to the download.")),("model", schema::described_string("Device type ID of the simulator to create.")),("name", schema::described_string("Name of the device to create; default: the model's name.")),("platform", schema::enumeration(&values::<DevicePlatform>())),("systemVersion", schema::described_string("System version to set up: an iOS version or an Android API level from the catalog."))], &["platform"]),
        annotations: support::mutating_annotations("Start platform setup", false, false),
        output_schema: Some(schema::root_object(&[("confirmationRequired", schema::boolean()),("disk", disk_schema()),("job", job_schema()),("license", schema::object(&[("id", schema::string()),("text", schema::string())], &["id","text"])),("licenseRequired", schema::boolean()),("message", schema::string()),("operation", schema::enumeration(&["status","catalog","license","detect","start","cancel"])),("platforms", platforms_schema()),("started", schema::boolean())], &["operation"])),
        meta: None,
    }
}

pub(crate) fn cancel_platform_setup() -> Tool {
    Tool {
        name: "cancel_platform_setup".into(),
        title: "Cancel platform setup".into(),
        description: "Same as `trail setup cancel`. Stops the running setup job of `platform`, or of its optional `component`, including a download another client (the Desktop, a second agent) may be watching. Read the result with get_platform_setup (`status`). Nothing happens when no job runs.".into(),
        input_schema: schema::root_object(&[("component", schema::described_string("Optional component whose job to stop (`app-instance`).")),("platform", schema::enumeration(&values::<DevicePlatform>()))], &["platform"]),
        annotations: support::mutating_annotations("Cancel platform setup", true, true),
        output_schema: Some(schema::root_object(&[("confirmationRequired", schema::boolean()),("disk", disk_schema()),("job", job_schema()),("license", schema::object(&[("id", schema::string()),("text", schema::string())], &["id","text"])),("licenseRequired", schema::boolean()),("message", schema::string()),("operation", schema::enumeration(&["status","catalog","license","detect","start","cancel"])),("platforms", platforms_schema()),("started", schema::boolean())], &["operation"])),
        meta: None,
    }
}

pub(crate) fn remove_platform_component() -> Tool {
    let title = "Remove a platform component";
    Tool {
        name: "remove_platform_component".into(),
        title: title.into(),
        description: "Same as `trail setup remove`. Remove an optional component installed by Trail (distribution.managed in get_platform_setup). Ask the person first. Follow the job with get_platform_setup (status).".into(),
        input_schema: schema::root_object(
            &[
                ("platform", schema::enumeration(&values::<DevicePlatform>())),
                ("component", schema::enumeration(&["app-instance"])),
            ],
            &["platform", "component"],
        ),
        annotations: support::mutating_annotations(title, true, true),
        output_schema: Some(schema::root_object(
            &[
                ("operation", schema::enumeration(&["remove"])),
                ("started", schema::boolean()),
                ("job", job_schema()),
                ("message", schema::string()),
            ],
            &["operation", "started", "job", "message"],
        )),
        meta: None,
    }
}

fn disk_schema() -> Value {
    schema::object(
        &[("freeBytes", schema::integer_range(Some(0), None)), ("volume", schema::string())],
        &["freeBytes", "volume"],
    )
}

fn job_schema() -> Value {
    schema::object(
        &[
            ("bytesDone", schema::integer_range(Some(0), None)),
            ("bytesPerSecond", schema::number_range(Some(0.0), None)),
            ("bytesResumedFrom", schema::integer_range(Some(0), None)),
            ("bytesTotal", schema::integer_range(Some(0), None)),
            ("component", schema::string()),
            ("consecutiveFailures", schema::integer_range(Some(0), None)),
            ("id", schema::string()),
            (
                "outcome",
                json!({"oneOf": [schema::object(&[("succeeded", schema::object(&[], &[]))], &["succeeded"]),schema::object(&[("cancelled", schema::object(&[], &[]))], &["cancelled"]),schema::object(&[("interrupted", schema::object(&[], &[]))], &["interrupted"]),schema::object(&[("failed", schema::object(&[("_0", schema::enumeration(&["network","server","timeout","disk","tool","integrity","in_use","unknown"]))], &["_0"]))], &["failed"])]}),
            ),
            (
                "phase",
                schema::enumeration(&[
                    "preparing",
                    "downloading",
                    "waiting_network",
                    "stalled",
                    "installing",
                    "creating",
                    "cancelling",
                ]),
            ),
            ("platform", schema::enumeration(&values::<DevicePlatform>())),
            ("resumable", schema::boolean()),
            ("startedAt", schema::described_string("ISO 8601.")),
            ("stepIndex", schema::integer_range(Some(0), None)),
            ("steps", schema::array(schema::enumeration(&["download", "install", "create_device", "remove"]))),
            ("updatedAt", schema::described_string("ISO 8601.")),
        ],
        &["id", "platform", "steps", "phase", "consecutiveFailures", "startedAt", "updatedAt", "resumable"],
    )
}

pub(super) fn platforms_schema() -> Value {
    schema::array(schema::object(
        &[
            (
                "catalog",
                schema::object(
                    &[
                        (
                            "models",
                            schema::array(schema::object(
                                &[("id", schema::string()), ("name", schema::string())],
                                &["id", "name"],
                            )),
                        ),
                        (
                            "systems",
                            schema::array(schema::object(
                                &[
                                    ("build", schema::string()),
                                    ("downloadBytes", schema::integer_range(Some(0), None)),
                                    ("installed", schema::boolean()),
                                    ("unsupportedReason", unsupported_reason_schema()),
                                    ("version", schema::string()),
                                ],
                                &["version", "installed"],
                            )),
                        ),
                    ],
                    &["models", "systems"],
                ),
            ),
            ("componentJobs", schema::array(job_schema())),
            (
                "components",
                schema::array(schema::object(
                    &[
                        (
                            "distribution",
                            schema::object(
                                &[
                                    ("version", schema::string()),
                                    ("source", schema::string()),
                                    ("licenseID", schema::string()),
                                    ("downloadBytes", schema::integer_range(Some(0), None)),
                                    ("managed", schema::boolean()),
                                ],
                                &["version", "source", "licenseID", "downloadBytes", "managed"],
                            ),
                        ),
                        ("id", schema::string()),
                        ("installed", schema::boolean()),
                        ("path", schema::string()),
                        ("version", schema::string()),
                    ],
                    &["id", "installed"],
                )),
            ),
            (
                "device",
                schema::object(
                    &[("exists", schema::boolean()), ("modelID", schema::string()), ("name", schema::string())],
                    &["name", "exists"],
                ),
            ),
            ("job", job_schema()),
            (
                "licenses",
                schema::array(schema::object(
                    &[("accepted", schema::boolean()), ("id", schema::string())],
                    &["id", "accepted"],
                )),
            ),
            (
                "plan",
                schema::array(schema::object(
                    &[
                        (
                            "blockedBy",
                            json!({"oneOf": [schema::object(&[("insufficientDisk", schema::object(&[("freeBytes", schema::integer_range(Some(0), None)),("needBytes", schema::integer_range(Some(0), None))], &["needBytes","freeBytes"]))], &["insufficientDisk"]),schema::object(&[("toolchain", schema::object(&[("reason", unsupported_reason_schema())], &["reason"]))], &["toolchain"]),schema::object(&[("deviceInUse", schema::object(&[("deviceID", schema::string())], &["deviceID"]))], &["deviceInUse"])]}),
                        ),
                        ("component", schema::string()),
                        ("downloadBytes", schema::integer_range(Some(0), None)),
                        ("kind", schema::enumeration(&["download", "install", "create_device", "remove"])),
                        ("peakDiskBytes", schema::integer_range(Some(0), None)),
                    ],
                    &["kind"],
                )),
            ),
            ("platform", schema::enumeration(&values::<DevicePlatform>())),
            ("reason", unsupported_reason_schema()),
            ("status", schema::enumeration(&["checking", "ready", "needs_action", "unsupported"])),
            (
                "system",
                schema::object(
                    &[
                        ("build", schema::string()),
                        ("installed", schema::boolean()),
                        ("name", schema::string()),
                        ("version", schema::string()),
                    ],
                    &["name", "version", "installed"],
                ),
            ),
            (
                "toolchain",
                schema::object(
                    &[
                        ("minimumVersion", schema::string()),
                        ("name", schema::string()),
                        ("path", schema::string()),
                        ("version", schema::string()),
                    ],
                    &["name", "version"],
                ),
            ),
        ],
        &["platform", "status", "plan", "licenses", "components"],
    ))
}

fn unsupported_reason_schema() -> Value {
    schema::enumeration(&[
        "xcode_not_installed",
        "xcode_unsupported",
        "xcode_needs_first_launch",
        "macos_unsupported",
        "runtime_missing",
        "device_missing",
        "tools_missing",
        "tools_outdated",
        "apple_usb_service_missing",
        "apple_usb_service_stopped",
        "administrator_unreachable",
    ])
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("get_platform_setup", get);
    handlers.tool("start_platform_setup", start);
    handlers.tool("cancel_platform_setup", cancel);
    handlers.tool("remove_platform_component", remove);
}

#[derive(Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Operation {
    Status,
    Catalog,
    License,
    Detect,
}

#[derive(Deserialize)]
struct GetArguments {
    operation: Operation,
    platform: Option<DevicePlatform>,
    id: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct StartArguments {
    platform: Option<DevicePlatform>,
    confirm: Option<bool>,
    build: Option<String>,
    model: Option<String>,
    accept_licenses: Option<Vec<String>>,
    system_version: Option<String>,
    name: Option<String>,
    components: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct RemoveArguments {
    platform: DevicePlatform,
    component: String,
}

#[derive(Deserialize)]
struct CancelArguments {
    platform: Option<DevicePlatform>,
    component: Option<String>,
}

#[derive(Default, Serialize)]
#[serde(rename_all = "camelCase")]
struct Answer {
    operation: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    started: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    confirmation_required: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    license_required: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    platforms: Option<Vec<TrailPlatformSetupEntry>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    disk: Option<TrailPlatformSetupDisk>,
    #[serde(skip_serializing_if = "Option::is_none")]
    job: Option<TrailPlatformSetupJob>,
    #[serde(skip_serializing_if = "Option::is_none")]
    license: Option<TrailPlatformSetupLicenseText>,
}

impl Answer {
    /// The states of the platforms the call asked about, all of them when it named none.
    fn states(operation: &'static str, snapshot: TrailPlatformSetupSnapshot, platform: Option<DevicePlatform>) -> Self {
        let mut platforms = snapshot.platforms;
        platforms.retain(|entry| platform.is_none_or(|platform| entry.platform == platform));
        Self { operation, platforms: Some(platforms), disk: Some(snapshot.disk), ..Self::default() }
    }

    fn told(&self) -> ToolAnswer {
        crate::tool_context::answer(&self.summary(), self)
    }

    fn summary(&self) -> String {
        if let Some(message) = &self.message {
            return message.clone();
        }
        let platforms: Vec<String> = self
            .platforms
            .iter()
            .flatten()
            .flat_map(|entry| {
                let platform = entry.platform.as_str();
                let running = entry.job.as_ref().filter(|job| job.outcome.is_none()).map(|job| job.phase.as_str());
                let components = entry.component_jobs.iter().filter(|job| job.outcome.is_none()).map(move |job| {
                    format!("{platform} {} {}", job.component.as_deref().unwrap_or("component"), job.phase.as_str())
                });
                std::iter::once(format!("{platform} {}", running.unwrap_or_else(|| state(entry)))).chain(components)
            })
            .collect();
        if platforms.is_empty() {
            return "No platforms.".to_owned();
        }
        let in_use = self.platforms.iter().flatten().flat_map(|entry| &entry.component_jobs).any(|job| {
            job.outcome == Some(TrailPlatformSetupOutcome::Failed { class: TrailPlatformSetupFailureClass::InUse })
        });
        let next = if in_use {
            " The component was not changed because app instances are open. Discard them (list_instances, discard_instance), then try again."
        } else {
            ""
        };
        platforms.join("; ") + "." + next
    }
}

fn state(entry: &TrailPlatformSetupEntry) -> &'static str {
    entry.reason.as_ref().map_or_else(|| entry.status.as_str(), |reason| reason.as_str())
}

async fn get(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: GetArguments = decode(arguments, &["operation", "platform", "id"])?;
    if arguments.operation != Operation::License && arguments.id.is_some() {
        return refuse("id applies only to operation license.");
    }
    let answer = match arguments.operation {
        Operation::Status => Answer::states("status", context.client.platform_setup().await?, arguments.platform),
        Operation::Detect => {
            Answer::states("detect", context.client.detect_platform_setup().await?, arguments.platform)
        }
        Operation::License => {
            let platform = required(arguments.platform, "license")?;
            let Some(id) = arguments.id.filter(|id| !id.is_empty()) else {
                return refuse("Missing required argument: id (for operation license).");
            };
            let text = context.client.platform_setup_license(wire(platform), &id).await?;
            Answer {
                operation: "license",
                message: Some(format!("License {id}.")),
                license: Some(text),
                ..Answer::default()
            }
        }
        Operation::Catalog => {
            let platform = required(arguments.platform, "catalog")?;
            let entry = entry(context.client.platform_setup().await?.platforms, platform)?;
            Answer {
                operation: "catalog",
                message: Some(catalog_text(&entry)),
                platforms: Some(vec![entry]),
                ..Answer::default()
            }
        }
    };
    answer.told()
}

async fn remove(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let request: RemoveArguments = decode(arguments, &["platform", "component"])?;
    let job = context
        .client
        .remove_platform_component(request.platform, request.component, TrailCallConfirmation::is_confirmed())
        .await?;
    Answer { operation: "remove", ..started(job) }.told()
}

async fn cancel(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: CancelArguments = decode(arguments, &["platform", "component"])?;
    let platform = required(arguments.platform, "cancel")?;
    let component = arguments.component;
    let name =
        component.as_ref().map_or_else(|| platform.as_str().to_owned(), |id| format!("{} {id}", platform.as_str()));
    let job = context.client.cancel_platform_setup(wire(platform), component).await?;
    let message = match &job {
        None => format!("No {name} setup was running."),
        Some(_) => format!("Cancelling the {name} setup. Check get_platform_setup (status) for the result."),
    };
    Answer { operation: "cancel", message: Some(message), job, ..Answer::default() }.told()
}

async fn start(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: StartArguments = decode(
        arguments,
        &["platform", "confirm", "build", "model", "acceptLicenses", "systemVersion", "name", "components"],
    )?;
    let platform = required(arguments.platform, "start")?;
    let custom_plan = arguments.build.is_some()
        || arguments.model.is_some()
        || arguments.system_version.is_some()
        || arguments.name.is_some()
        || arguments.components.as_ref().is_some_and(|components| !components.is_empty());
    // The server takes `confirm` out of the arguments of every call and keeps it as the call's own.
    let confirmed = arguments.confirm == Some(true) || TrailCallConfirmation::is_confirmed();
    let request = TrailPlatformSetupStart {
        platform,
        confirm: confirmed,
        build: arguments.build,
        model: arguments.model,
        accepted_licenses: arguments.accept_licenses.unwrap_or_default(),
        system_version: arguments.system_version,
        device_name: arguments.name,
        components: arguments.components.unwrap_or_default(),
    };
    if custom_plan {
        return start_custom_plan(&context, request).await;
    }
    let snapshot = context.client.platform_setup().await?;
    let entry = entry(snapshot.platforms, platform)?;
    let running = entry.job.as_ref().is_some_and(|job| job.outcome.is_none());
    if !running && let Some(refusal) = what_is_missing(&entry, &snapshot.disk, &request) {
        return Answer {
            operation: "start",
            started: Some(false),
            platforms: Some(vec![entry]),
            disk: Some(snapshot.disk),
            ..refusal
        }
        .told();
    }
    started(context.client.start_platform_setup(request).await?).told()
}

/// Why a setup does not start as asked: nothing to run, a license nobody accepted, or a person who
/// was not asked yet.
fn what_is_missing(
    entry: &TrailPlatformSetupEntry,
    disk: &TrailPlatformSetupDisk,
    request: &TrailPlatformSetupStart,
) -> Option<Answer> {
    let platform = entry.platform.as_str();
    if entry.plan.is_empty() {
        let message = if entry.status == TrailPlatformSetupStatus::Ready {
            format!("{platform} is ready; nothing to set up.")
        } else {
            format!("Trail has nothing to run for {platform} ({}).", state(entry))
        };
        return Some(Answer { message: Some(message), ..Answer::default() });
    }
    let pending: Vec<&str> = entry
        .licenses
        .iter()
        .filter(|license| !license.accepted && !request.accepted_licenses.contains(&license.id))
        .map(|license| license.id.as_str())
        .collect();
    if !pending.is_empty() {
        return Some(licenses_to_accept(&pending.join(", ")));
    }
    if request.confirm {
        return None;
    }
    let download: i64 = entry.plan.iter().filter_map(|step| step.download_bytes).sum();
    let mut message = format!("Nothing started. This sets up {platform}");
    if download > 0 {
        message += &format!(" and downloads about {}", gigabytes(download));
    }
    if let Some(peak) = entry.plan.iter().filter_map(|step| step.peak_disk_bytes).max() {
        let free = gigabytes(disk.free_bytes);
        message += &format!(", needing up to {} free ({free} free now)", gigabytes(peak));
    }
    message += ". Ask the person; if they agree, call again with confirm: true.";
    Some(Answer { confirmation_required: Some(true), message: Some(message), ..Answer::default() })
}

/// For a component or a new device, the daemon says what the person must accept or confirm.
async fn start_custom_plan(context: &ToolContext, request: TrailPlatformSetupStart) -> ToolAnswer {
    let error = match context.client.start_platform_setup(request).await {
        Ok(job) => return started(job).told(),
        Err(error) => error,
    };
    let detail = |key: &str| error.details.iter().find(|detail| detail.key == key).map(|detail| detail.value.as_str());
    let refusal = if error.code == TrailClientErrorCode::ConfirmationRequired {
        let summary = detail("summary").unwrap_or("This runs the requested setup plan.");
        let message =
            format!("Nothing started. {summary} Ask the person; if they agree, call again with confirm: true.");
        Answer { confirmation_required: Some(true), message: Some(message), ..Answer::default() }
    } else if error.code == TrailClientErrorCode::LicenseRequired {
        licenses_to_accept(detail("licenses").unwrap_or_default())
    } else {
        return Err(error.into());
    };
    Answer { operation: "start", started: Some(false), ..refusal }.told()
}

fn licenses_to_accept(ids: &str) -> Answer {
    let message = format!(
        "Nothing started. License(s) to accept: {ids}. Read each with get_platform_setup (license), show it to the person, then call start_platform_setup again with acceptLicenses."
    );
    Answer { license_required: Some(true), message: Some(message), ..Answer::default() }
}

fn started(job: TrailPlatformSetupJob) -> Answer {
    let message = "Started. Call get_platform_setup (status) to follow the job; it keeps running without this call.";
    Answer {
        operation: "start",
        started: Some(true),
        message: Some(message.to_owned()),
        job: Some(job),
        ..Answer::default()
    }
}

fn entry(
    platforms: Vec<TrailPlatformSetupEntry>,
    platform: DevicePlatform,
) -> Result<TrailPlatformSetupEntry, ToolFailure> {
    platforms.into_iter().find(|entry| entry.platform == platform).ok_or_else(|| {
        TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            format!("{} setup is not available on {THIS_HOST}.", platform.as_str()),
        )
        .into()
    })
}

fn required(platform: Option<DevicePlatform>, operation: &str) -> Result<DevicePlatform, ToolFailure> {
    match platform {
        Some(platform) => Ok(platform),
        None => refuse(format!("Missing required argument: platform (for {operation}).")),
    }
}

fn wire(platform: DevicePlatform) -> api::DevicePlatform {
    match platform {
        DevicePlatform::Ios => api::DevicePlatform::Ios,
        DevicePlatform::Android => api::DevicePlatform::Android,
    }
}

fn catalog_text(entry: &TrailPlatformSetupEntry) -> String {
    let Some(catalog) = &entry.catalog else {
        return format!("No catalog for {}: {}.", entry.platform.as_str(), state(entry));
    };
    let listed = |lines: Vec<String>| if lines.is_empty() { "none".to_owned() } else { lines.join(", ") };
    let models = catalog.models.iter().map(|model| format!("{} ({})", model.name, model.id)).collect();
    let systems = catalog.systems.iter().map(system_text).collect();
    format!("Models: {}. Systems: {}.", listed(models), listed(systems))
}

fn system_text(system: &TrailPlatformSetupSystem) -> String {
    let mut line = system.version.clone();
    if let Some(build) = &system.build {
        line += &format!(" ({build})");
    }
    if system.installed {
        line += " installed";
    } else if let Some(reason) = &system.unsupported_reason {
        line += &format!(" unsupported: {}", reason.as_str());
    } else if let Some(bytes) = system.download_bytes {
        line += &format!(" {}", gigabytes(bytes));
    }
    line
}

fn gigabytes(bytes: i64) -> String {
    let value = bytes as f64 / 1_000_000_000.0;
    let text = if value >= 10.0 { format!("{:.0}", value.round()) } else { format!("{value:.1}") };
    format!("{} GB", text.strip_suffix(".0").unwrap_or(&text))
}
