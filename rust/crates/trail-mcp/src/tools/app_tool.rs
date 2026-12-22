//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::values::*;
use serde_json::json;

pub(crate) fn list_apps() -> Tool {
    Tool {
        name: "list_apps".into(),
        title: "List applications".into(),
        description: "Lists the applications installed on a Trail device and which one is selected. Read one application with get_app; change them with launch_app, terminate_app, install_app, open_url and select_app.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"deviceId": support::device_id_schema(),"operation": schema::constant_string("list")}),"required": [],"type": "object"})),
        annotations: support::read_only_annotations("List applications"),
        output_schema: Some(schema::root_object(&[("applications", schema::array(schema::object(&[("applicationID", schema::string()),("build", schema::string()),("isSystem", schema::boolean()),("name", schema::string()),("version", schema::string())], &["applicationID","name","isSystem"]))),("selectedApplicationId", schema::string())], &["applications"])),
        meta: None,
    }
}

pub(crate) fn get_app() -> Tool {
    Tool {
        name: "get_app".into(),
        title: "Get an application".into(),
        description: "Reads one application: context (the focused application, every application on screen, and the selected application's presence; the default view of the front), icon (its icon) or info (its details; includeDataSize also measures its data). icon and info need applicationId; info uses the selected application when it is omitted.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("context"))], &["operation"]),schema::object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("icon"))], &["operation","applicationId"]),schema::object(&[("applicationId", schema::described_string("Application identifier. Uses the selected application when omitted.")),("deviceId", support::device_id_schema()),("includeDataSize", schema::described_boolean("Also measure the data.")),("operation", schema::constant_string("info"))], &["operation"])]),
        annotations: support::read_only_annotations("Get an application"),
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("app", schema::string()),("deviceId", schema::string()),("selectedApplicationId", schema::string()),("surface", schema::enumeration(&values::<ApplicationContextSurface>())),("visible", schema::array(schema::string()))], &["surface"]),schema::object(&[("applicationId", schema::string()),("available", schema::boolean()),("byteCount", schema::integer_range(Some(0), None)),("mediaType", schema::string()),("revision", schema::string()),("sha256", schema::string()),("unavailableReason", schema::enumeration(&values::<ApplicationIconUnavailableReason>()))], &["applicationId","available","byteCount"]),schema::object(&[("application", schema::object(&[("applicationID", schema::string()),("build", schema::string()),("bundlePath", schema::string()),("isSystem", schema::boolean()),("name", schema::string()),("version", schema::string())], &["applicationID","name","isSystem"])),("buildType", schema::enumeration(&values::<ApplicationBuildType>())),("bundleSizeBytes", schema::integer_range(Some(0), None)),("compileSDKVersion", schema::string()),("dataAccess", schema::enumeration(&values::<ApplicationDataAccess>())),("dataContainerPath", schema::string()),("dataSizeBytes", schema::integer_range(Some(0), None)),("distribution", schema::enumeration(&values::<ApplicationDistribution>())),("installedAt", schema::string()),("linkDomains", schema::array(schema::string())),("minimumOSVersion", schema::string()),("targetSDKVersion", schema::string()),("updatedAt", schema::string()),("urlSchemes", schema::array(schema::string())),("xcodeBuild", schema::string()),("xcodeVersion", schema::string())], &["application"])])),
        meta: None,
    }
}

pub(crate) fn launch_app() -> Tool {
    Tool {
        name: "launch_app".into(),
        title: "Launch or activate an application".into(),
        description: "Launches an application (relaunch restarts it) or brings a running one to the front (operation activate). Both act on the selected application when applicationId is omitted.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::described_string("Application identifier. Uses the selected application when omitted.")),("arguments", schema::array(schema::string())),("deviceId", support::device_id_schema()),("operation", schema::constant_string("launch")),("relaunch", schema::boolean())], &["operation"]),schema::object(&[("applicationId", schema::described_string("Application identifier. Uses the selected application when omitted.")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("activate"))], &["operation"])]),
        annotations: support::mutating_annotations("Launch or activate an application", false, false),
        output_schema: Some(schema::root_object(&[("app", schema::string()),("completed", schema::boolean()),("operation", schema::enumeration(&["select","install","uninstall","launch","activate","terminate","reset","clear_data","open_url"]))], &["operation","completed"])),
        meta: None,
    }
}

pub(crate) fn terminate_app() -> Tool {
    Tool {
        name: "terminate_app".into(),
        title: "Terminate an application".into(),
        description: "Quits an application; it acts on the selected application when applicationId is omitted. To also clear its data use erase_app.".into(),
        input_schema: schema::as_root(json!({"additionalProperties": false,"properties": json!({"applicationId": schema::described_string("Application identifier. Uses the selected application when omitted."),"deviceId": support::device_id_schema(),"operation": schema::constant_string("terminate")}),"required": [],"type": "object"})),
        annotations: support::mutating_annotations("Terminate an application", false, true),
        output_schema: Some(schema::root_object(&[("app", schema::string()),("completed", schema::boolean()),("operation", schema::enumeration(&["select","install","uninstall","launch","activate","terminate","reset","clear_data","open_url"]))], &["operation","completed"])),
        meta: None,
    }
}

pub(crate) fn install_app() -> Tool {
    Tool {
        name: "install_app".into(),
        title: "Install an application".into(),
        description: "Installs a local .app, .ipa or .apk on the device (launch: true also launches it). Remove one with erase_app.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema()),("launch", schema::described_boolean("Launch the installed application right after installing it.")),("operation", schema::constant_string("install")),("path", schema::described_string("Absolute path to a local application artifact: .app or .ipa for iOS, .apk for Android."))], &["path"]),
        annotations: support::mutating_annotations("Install an application", false, false),
        output_schema: Some(schema::root_object(&[("app", schema::string()),("completed", schema::boolean()),("operation", schema::enumeration(&["select","install","uninstall","launch","activate","terminate","reset","clear_data","open_url"]))], &["operation","completed"])),
        meta: None,
    }
}

pub(crate) fn open_url() -> Tool {
    Tool {
        name: "open_url".into(),
        title: "Open a URL".into(),
        description: "Opens an absolute URL (deep link or web address) on the device.".into(),
        input_schema: schema::root_object(
            &[
                ("deviceId", support::device_id_schema()),
                ("operation", schema::constant_string("open_url")),
                (
                    "url",
                    schema::described_string("Absolute URL, including its scheme."),
                ),
            ],
            &["url"],
        ),
        annotations: support::mutating_annotations("Open a URL", false, false),
        output_schema: Some(schema::root_object(
            &[
                ("app", schema::string()),
                ("completed", schema::boolean()),
                (
                    "operation",
                    schema::enumeration(&[
                        "select",
                        "install",
                        "uninstall",
                        "launch",
                        "activate",
                        "terminate",
                        "reset",
                        "clear_data",
                        "open_url",
                    ]),
                ),
            ],
            &["operation", "completed"],
        )),
        meta: None,
    }
}

pub(crate) fn select_app() -> Tool {
    Tool {
        name: "select_app".into(),
        title: "Select an application".into(),
        description: "Selects the application that launch_app, terminate_app and the other tools act on when applicationId is omitted.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("select"))], &["applicationId"]),
        annotations: support::mutating_annotations("Select an application", false, true),
        output_schema: Some(schema::root_object(&[("app", schema::string()),("completed", schema::boolean()),("operation", schema::enumeration(&["select","install","uninstall","launch","activate","terminate","reset","clear_data","open_url"]))], &["operation","completed"])),
        meta: None,
    }
}

pub(crate) fn erase_app() -> Tool {
    Tool {
        name: "erase_app".into(),
        title: "Erase an application".into(),
        description: "Erases an application's state on the device: uninstall removes it with its data; reset clears its data and opens it again; clear_data quits it and clears its data, leaving it installed and closed (reset and clear_data act on the selected application when applicationId is omitted). What is erased does not come back: do it only when the user asked for it or for a clean application.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("uninstall"))], &["operation","applicationId"]),schema::object(&[("applicationId", schema::described_string("Application identifier. Uses the selected application when omitted.")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("reset"))], &["operation"]),schema::object(&[("applicationId", schema::described_string("Application identifier. Uses the selected application when omitted.")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("clear_data"))], &["operation"])]),
        annotations: support::mutating_annotations("Erase an application", true, true),
        output_schema: Some(schema::root_object(&[("applicationID", schema::string()),("deviceID", schema::string()),("generation", schema::integer_range(Some(0), None)),("metadata", common::response_metadata()),("operation", schema::enumeration(&["select","install","uninstall","launch","activate","terminate","reset","clear_data","open_url"])),("selectedApplicationID", schema::string()),("sequence", schema::integer_range(Some(0), None)),("sessionID", schema::string())], &["operation","deviceID","sessionID","generation","sequence","metadata"])),
        meta: None,
    }
}

pub(crate) fn export_app() -> Tool {
    Tool {
        name: "export_app".into(),
        title: "Export an application".into(),
        description: "Copies an installed application to a folder on this Mac: the .app on iOS, the base and split APKs on Android. Never overwrites a file; system applications cannot be exported.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("destination", schema::described_string("Absolute folder on this Mac.")),("deviceId", support::device_id_schema()),("operation", schema::constant_string("export"))], &["applicationId","destination"]),
        annotations: support::mutating_annotations("Export an application", false, false),
        output_schema: Some(schema::root_object(&[("applicationID", schema::string()),("files", schema::array(schema::string())),("metadata", common::response_metadata())], &["applicationID","files","metadata"])),
        meta: None,
    }
}
