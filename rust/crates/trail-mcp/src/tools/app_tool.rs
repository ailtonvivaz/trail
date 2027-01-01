//! The tools of this group: names, text, schemas and hints, and what each one does.

use super::deep_links_tool::has_scheme;
use crate::arguments::decode;
use crate::common;
use crate::result::{self, ToolFailure};
use crate::schema;
use crate::support;
use crate::support::absolute_path;
use crate::tool::Tool;
use crate::tool_context::{
    Handlers, ToolAnswer, ToolArguments, ToolContext, ToolSplit, answer, operation, refuse, structured,
};
use crate::values::*;
use serde::Deserialize;
use serde_json::json;
use trail_base::this_host;
use trail_client::ApplicationInstallLaunch;
use trail_client_models::{
    ApplicationBrief, ApplicationContextSnapshot, ApplicationContextSurface, ApplicationFrontBrief,
    ApplicationIconSummary, ApplicationInfoBrief, ApplicationLaunchOptions, ApplicationListBrief,
    ApplicationOperationReceipt,
};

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
        output_schema: Some(schema::root_any_of(vec![schema::object(&[("app", schema::string()),("deviceId", schema::string()),("selectedApplicationId", schema::string()),("surface", schema::enumeration(&values::<ApplicationContextSurface>())),("visible", schema::array(schema::string()))], &["surface"]),schema::object(&[("applicationId", schema::string()),("available", schema::boolean()),("byteCount", schema::integer_range(Some(0), None)),("mediaType", schema::string()),("revision", schema::string()),("sha256", schema::string()),("unavailableReason", schema::enumeration(&values::<ApplicationIconUnavailableReason>()))], &["applicationId","available","byteCount"]),schema::object(&[("application", schema::object(&[("applicationID", schema::string()),("build", schema::string()),("bundlePath", schema::string()),("isSystem", schema::boolean()),("name", schema::string()),("version", schema::string())], &["applicationID","name","isSystem"])),("buildType", schema::enumeration(&values::<ApplicationBuildType>())),("bundleSizeBytes", schema::integer_range(Some(0), None)),("compileSDKVersion", schema::string()),("dataAccess", schema::enumeration(&values::<ApplicationDataAccess>())),("dataContainerPath", schema::string()),("dataSizeBytes", schema::integer_range(Some(0), None)),("distribution", schema::enumeration(&values::<ApplicationDistribution>())),("installedAt", schema::string()),("linkDomains", schema::array(schema::string())),("minimumOSVersion", schema::string()),("pushUnavailableReason", schema::string()),("targetSDKVersion", schema::string()),("updatedAt", schema::string()),("urlSchemes", schema::array(schema::string())),("xcodeBuild", schema::string()),("xcodeVersion", schema::string())], &["application"])])),
        meta: None,
    }
}

pub(crate) fn launch_app() -> Tool {
    Tool {
        name: "launch_app".into(),
        title: "Launch or activate an application".into(),
        description: "Launches the selected or named app, or brings it forward (activate). A relaunch restarts the app. In an Android app instance it recreates the activities in the same process.".into(),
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
                ("url", schema::described_string("Absolute URL, including its scheme.")),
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
        description: concat!("Copies an installed application to a folder on ", this_host!(), ": the .app on iOS, the base and split APKs on Android. Never overwrites a file; system applications cannot be exported.").into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Application identifier (bundle ID on iOS, package name on Android).")),("destination", schema::described_string(concat!("Absolute folder on ", this_host!(), "."))),("deviceId", support::device_id_schema()),("operation", schema::constant_string("export"))], &["applicationId","destination"]),
        annotations: support::mutating_annotations("Export an application", false, false),
        output_schema: Some(schema::root_object(&[("applicationID", schema::string()),("files", schema::array(schema::string())),("metadata", common::response_metadata())], &["applicationID","files","metadata"])),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.split("list_apps", ToolSplit::of(&["list"]), run);
    handlers.split("get_app", ToolSplit::of(&["context", "icon", "info"]), run);
    handlers.split("launch_app", ToolSplit::of(&["launch", "activate"]), run);
    handlers.split("terminate_app", ToolSplit::of(&["terminate"]), run);
    handlers.split("install_app", ToolSplit::of(&["install"]), run);
    handlers.split("open_url", ToolSplit::of(&["open_url"]), run);
    handlers.split("select_app", ToolSplit::of(&["select"]), run);
    handlers.split("erase_app", ToolSplit::of(&["uninstall", "reset", "clear_data"]), run);
    handlers.split("export_app", ToolSplit::of(&["export"]), run);
}

#[derive(Clone, Copy)]
enum Operation {
    List,
    Context,
    Select,
    Install,
    Uninstall,
    Launch,
    Activate,
    Terminate,
    Reset,
    ClearData,
    OpenUrl,
    Icon,
    Info,
    Export,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    path: Option<String>,
    relaunch: Option<bool>,
    launch: Option<bool>,
    arguments: Option<Vec<String>>,
    url: Option<String>,
    include_data_size: Option<bool>,
    destination: Option<String>,
}

impl Arguments {
    fn application(&self, operation: &str) -> Result<&str, ToolFailure> {
        match &self.application_id {
            Some(id) => Ok(id),
            None => refuse(format!("Application {operation} requires applicationId.")),
        }
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (operation, keys) = operation(
        &arguments,
        &[
            ("list", Operation::List, &["deviceId"]),
            ("context", Operation::Context, &["deviceId"]),
            ("select", Operation::Select, &["deviceId", "applicationId"]),
            ("install", Operation::Install, &["deviceId", "path", "launch"]),
            ("uninstall", Operation::Uninstall, &["deviceId", "applicationId"]),
            ("launch", Operation::Launch, &["deviceId", "applicationId", "relaunch", "arguments"]),
            ("activate", Operation::Activate, &["deviceId", "applicationId"]),
            ("terminate", Operation::Terminate, &["deviceId", "applicationId"]),
            ("reset", Operation::Reset, &["deviceId", "applicationId"]),
            ("clear_data", Operation::ClearData, &["deviceId", "applicationId"]),
            ("open_url", Operation::OpenUrl, &["deviceId", "url"]),
            ("icon", Operation::Icon, &["deviceId", "applicationId"]),
            ("info", Operation::Info, &["deviceId", "applicationId", "includeDataSize"]),
            ("export", Operation::Export, &["deviceId", "applicationId", "destination"]),
        ],
        "Application operation must be one of: list, context, select, install, uninstall, launch, activate, terminate, reset, clear_data, open_url, icon, info, export.",
    )?;
    let arguments: Arguments = decode(arguments, &keys)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let named = arguments.application_id.as_deref();
    let client = &context.client;
    match operation {
        Operation::List => {
            let list = client.list_applications(&device).await?;
            let selected =
                list.selected_application_id.as_ref().map(|id| format!("; selected {id}")).unwrap_or_default();
            let text = format!("Listed {} applications{selected}.", list.applications.len());
            answer(&text, &ApplicationListBrief::from(&list))
        }
        Operation::Context => {
            let front = client.application_context(&device).await?;
            answer(&context_text(&front), &ApplicationFrontBrief::from(&front))
        }
        Operation::Select => told(&client.select_application(&device, arguments.application("select")?).await?),
        Operation::Install => install(&context, &device, &arguments).await,
        Operation::Uninstall => {
            told_whole(&client.uninstall_application(&device, arguments.application("uninstall")?).await?)
        }
        Operation::Launch => {
            let options = ApplicationLaunchOptions {
                relaunch: arguments.relaunch.unwrap_or(false),
                arguments: arguments.arguments.clone().unwrap_or_default(),
            };
            told(&client.launch_application(&device, named, &options).await?)
        }
        Operation::Activate => told(&client.activate_application(&device, named).await?),
        Operation::Terminate => told(&client.terminate_application(&device, named).await?),
        Operation::Reset => told_whole(&client.reset_application(&device, named).await?),
        Operation::ClearData => told_whole(&client.clear_application_data(&device, named).await?),
        Operation::OpenUrl => {
            let Some(url) = &arguments.url else {
                return refuse("Application open_url requires url.");
            };
            if !has_scheme(url) {
                return refuse("Application open_url url must be absolute and include a scheme.");
            }
            told(&client.open_url(&device, url).await?)
        }
        Operation::Info => {
            let with_size = arguments.include_data_size.unwrap_or(false);
            let details = client.application_details(&device, named, with_size).await?;
            let text = format!("Details of {}.", details.application.application_id);
            answer(&text, &ApplicationInfoBrief::from(&details))
        }
        Operation::Export => {
            let application = arguments.application("export")?;
            let Some(destination) = arguments.destination.as_deref().and_then(absolute_path) else {
                return refuse("Application export requires an absolute destination folder.");
            };
            let export = client.export_application(&device, Some(application), &destination).await?;
            answer(&format!("Exported {application} to {}.", export.files.join(", ")), &export)
        }
        Operation::Icon => icon(&context, &device, arguments.application("icon")?).await,
    }
}

async fn install(context: &ToolContext, device: &str, arguments: &Arguments) -> ToolAnswer {
    let Some(path) = &arguments.path else {
        return refuse("Application install requires path.");
    };
    let Some(bundle) = absolute_path(path) else {
        return refuse("Application install path must be absolute.");
    };
    let client = &context.client;
    if arguments.launch != Some(true) {
        return told(&client.install_application(device, &bundle).await?);
    }
    let options = ApplicationLaunchOptions { relaunch: false, arguments: Vec::new() };
    let result = ApplicationInstallLaunch::perform(client.install_application(device, &bundle), |application| {
        let options = &options;
        async move { client.launch_application(device, Some(&application), options).await }
    })
    .await?;
    let text = format!("Application install and launch completed{}.", target(&result.launch));
    answer(&text, &ApplicationBrief::from(&result.launch))
}

async fn icon(context: &ToolContext, device: &str, application: &str) -> ToolAnswer {
    let icon = context.client.application_icon_image(device, application).await?;
    let summary = ApplicationIconSummary::from(&icon.descriptor);
    match (&icon.data, &summary.media_type) {
        (Some(data), Some(media)) => {
            result::image(&format!("Icon of {application}."), data, media, structured(&summary)?, Vec::new())
        }
        _ => {
            let reason = summary.unavailable_reason.as_ref().map_or("unknown", |reason| reason.as_str());
            answer(&format!("{application} has no icon: {reason}."), &summary)
        }
    }
}

fn told(receipt: &ApplicationOperationReceipt) -> ToolAnswer {
    answer(&completed(receipt), &ApplicationBrief::from(receipt))
}

/// What erases something answers with the whole receipt.
fn told_whole(receipt: &ApplicationOperationReceipt) -> ToolAnswer {
    answer(&completed(receipt), receipt)
}

fn completed(receipt: &ApplicationOperationReceipt) -> String {
    format!("Application {} completed{}.", receipt.operation.as_str(), target(receipt))
}

fn target(receipt: &ApplicationOperationReceipt) -> String {
    receipt.application_id.as_ref().map(|id| format!(" for {id}")).unwrap_or_default()
}

fn context_text(context: &ApplicationContextSnapshot) -> String {
    let mut parts = vec![match context.surface {
        ApplicationContextSurface::Application => {
            format!("Focused: {}", context.surface_application_id.as_deref().unwrap_or("unknown application"))
        }
        ApplicationContextSurface::Home => "Focused: Home Screen".to_owned(),
        ApplicationContextSurface::SystemUi => "Focused: system UI".to_owned(),
        ApplicationContextSurface::Unknown => "Focused: unknown".to_owned(),
    }];
    if let Some(visible) = context.visible_application_ids.as_ref().filter(|visible| !visible.is_empty()) {
        parts.push(format!("on screen: {}", visible.join(", ")));
    }
    if let Some(selected) = &context.selected_application_id {
        let presence = context.application_presence.as_ref().map_or("unknown", |presence| presence.presence.as_str());
        parts.push(format!("selected: {selected} ({presence})"));
    }
    parts.join("; ") + "."
}
