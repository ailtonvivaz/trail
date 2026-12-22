//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::Value;
use serde_json::json;

pub(crate) fn get_platform_setup() -> Tool {
    Tool {
        name: "get_platform_setup".into(),
        title: "Get platform setup".into(),
        description: "Same as `trail setup status|catalog|license|detect`. `status`: what each platform needs before it has a device (state codes, plan, running job, free disk); also how to follow a running job. `catalog` (needs `platform`): the models and systems a new device can be made from (installed, download size, unsupported reason, and per system the `modelIds` it runs: pick the system, then one of its models). `license` (needs `platform`, `id`): the text of a license listed in `status`; show it, and pass the ids the person accepts as `acceptLicenses` to start_platform_setup. `detect` checks the host again now and returns the fresh status. Change things with start_platform_setup and cancel_platform_setup.".into(),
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
        description: "Same as `trail setup start`. Downloads and installs the iOS Simulator runtime and creates a simulator (or the Android system image and AVD) as a daemon job; needs `platform`. It downloads gigabytes, so ask the person first; without `confirm: true` it only returns the plan. It returns at once: follow the job with get_platform_setup (`status`). A second start joins the running job; stop it with cancel_platform_setup. `model`, `systemVersion` and/or `name` add one more device of that combination even when the platform is ready (downloads the system first when it is not installed); `model` is an id from the `catalog` of get_platform_setup (iOS device type, Android profile); iOS picks the system with `build` or `systemVersion` (a catalog version), Android with `systemVersion` (an API level). For a real Android device on a Mac without adb pass `components: [\"platform-tools\"]`: downloads only adb. Licenses listed in `status` need the person's OK: read them with get_platform_setup (`license`) and pass the accepted ids as `acceptLicenses`.".into(),
        input_schema: schema::root_object(&[("acceptLicenses", json!({"description": "License ids the person accepted.","items": schema::string(),"type": "array"})),("build", schema::described_string("Runtime build to install.")),("components", json!({"description": "Set up only these components. android: `platform-tools` (adb alone, no emulator or device). Not combinable with model, systemVersion, build or name.","items": schema::enumeration(&["platform-tools"]),"type": "array"})),("confirm", schema::described_boolean("The person agreed to the download.")),("model", schema::described_string("Device type ID of the simulator to create.")),("name", schema::described_string("Name of the device to create; default: the model's name.")),("platform", schema::enumeration(&values::<DevicePlatform>())),("systemVersion", schema::described_string("System version to set up: an iOS version or an Android API level from the catalog."))], &["platform"]),
        annotations: support::mutating_annotations("Start platform setup", false, false),
        output_schema: Some(schema::root_object(&[("confirmationRequired", schema::boolean()),("disk", disk_schema()),("job", job_schema()),("license", schema::object(&[("id", schema::string()),("text", schema::string())], &["id","text"])),("licenseRequired", schema::boolean()),("message", schema::string()),("operation", schema::enumeration(&["status","catalog","license","detect","start","cancel"])),("platforms", platforms_schema()),("started", schema::boolean())], &["operation"])),
        meta: None,
    }
}

pub(crate) fn cancel_platform_setup() -> Tool {
    Tool {
        name: "cancel_platform_setup".into(),
        title: "Cancel platform setup".into(),
        description: "Same as `trail setup cancel`. Stops the running setup job of `platform`, including a download another client (the Desktop, a second agent) may be watching. Read the result with get_platform_setup (`status`). Nothing happens when no job runs.".into(),
        input_schema: schema::root_object(&[("platform", schema::enumeration(&values::<DevicePlatform>()))], &["platform"]),
        annotations: support::mutating_annotations("Cancel platform setup", true, true),
        output_schema: Some(schema::root_object(&[("confirmationRequired", schema::boolean()),("disk", disk_schema()),("job", job_schema()),("license", schema::object(&[("id", schema::string()),("text", schema::string())], &["id","text"])),("licenseRequired", schema::boolean()),("message", schema::string()),("operation", schema::enumeration(&["status","catalog","license","detect","start","cancel"])),("platforms", platforms_schema()),("started", schema::boolean())], &["operation"])),
        meta: None,
    }
}

fn disk_schema() -> Value {
    schema::object(
        &[
            ("freeBytes", schema::integer_range(Some(0), None)),
            ("volume", schema::string()),
        ],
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
            ("consecutiveFailures", schema::integer_range(Some(0), None)),
            ("id", schema::string()),
            (
                "outcome",
                json!({"oneOf": [schema::object(&[("succeeded", schema::object(&[], &[]))], &["succeeded"]),schema::object(&[("cancelled", schema::object(&[], &[]))], &["cancelled"]),schema::object(&[("interrupted", schema::object(&[], &[]))], &["interrupted"]),schema::object(&[("failed", schema::object(&[("_0", schema::enumeration(&["network","server","timeout","disk","tool","integrity","unknown"]))], &["_0"]))], &["failed"])]}),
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
            (
                "steps",
                schema::array(schema::enumeration(&[
                    "download",
                    "install",
                    "create_device",
                ])),
            ),
            ("updatedAt", schema::described_string("ISO 8601.")),
        ],
        &[
            "id",
            "platform",
            "steps",
            "phase",
            "consecutiveFailures",
            "startedAt",
            "updatedAt",
            "resumable",
        ],
    )
}

fn platforms_schema() -> Value {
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
            (
                "components",
                schema::array(schema::object(
                    &[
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
                    &[
                        ("exists", schema::boolean()),
                        ("modelID", schema::string()),
                        ("name", schema::string()),
                    ],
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
                        (
                            "kind",
                            schema::enumeration(&["download", "install", "create_device"]),
                        ),
                        ("peakDiskBytes", schema::integer_range(Some(0), None)),
                    ],
                    &["kind"],
                )),
            ),
            ("platform", schema::enumeration(&values::<DevicePlatform>())),
            ("reason", unsupported_reason_schema()),
            (
                "status",
                schema::enumeration(&["checking", "ready", "needs_action", "unsupported"]),
            ),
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
    ])
}
