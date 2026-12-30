use std::path::PathBuf;
use trail_base::this_host;

use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, Parsing, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{
    ApplicationInstallLaunch, TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult,
};
use trail_client_models::{
    ApplicationBrief, ApplicationContextSnapshot, ApplicationContextSurface, ApplicationDetails, ApplicationFrontBrief,
    ApplicationIconSummary, ApplicationInfoBrief, ApplicationLaunchOptions, ApplicationListBrief,
    ApplicationOperationReceipt, SavedDeepLinkCollection,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct ApplicationCommand;

impl ApplicationCommand {
    pub fn command() -> Command {
        Command::new("app")
            .about("Inspect and control applications through the Runtime Session.")
            .subcommand(ApplicationListCommand::command())
            .subcommand(ApplicationContextCommand::command())
            .subcommand(ApplicationSelectCommand::command())
            .subcommand(ApplicationInstallCommand::command())
            .subcommand(ApplicationUninstallCommand::command())
            .subcommand(ApplicationLaunchCommand::command())
            .subcommand(ApplicationActivateCommand::command())
            .subcommand(ApplicationTerminateCommand::command())
            .subcommand(ApplicationResetCommand::command())
            .subcommand(ApplicationClearDataCommand::command())
            .subcommand(ApplicationInfoCommand::command())
            .subcommand(ApplicationExportCommand::command())
            .subcommand(ApplicationOpenDataCommand::command())
            .subcommand(ApplicationOpenURLCommand::command())
            .subcommand(SendPushCommand::command())
            .subcommand(ApplicationLinksCommand::command())
            .subcommand(ApplicationIconCommand::command())
    }
}

arguments! {
    pub struct ApplicationDeviceOptions {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct ApplicationListCommand {
        details: bool = Arg::flag().help("Also read each user app's details (one read per app; no data sizes)."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationListCommand {
    pub fn command() -> Command {
        Command::new("list").parses::<Self>()
    }
}

arguments! {
    /// What is on screen: the focused application, every application on screen (more than one on a
    /// split screen) and the selected application's presence.
    pub struct ApplicationContextCommand {
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationContextCommand {
    pub fn command() -> Command {
        Command::new("context")
            .about("Show the focused application, every application on screen, and the selected one's presence.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationSelectCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationSelectCommand {
    pub fn command() -> Command {
        Command::new("select").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationInstallCommand {
        path: String = Arg::argument().help("Path to a local application artifact (.app or .ipa for iOS, .apk for Android)."),
        launch: bool = Arg::flag().help("Launch the installed application right after installing it."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationInstallCommand {
    pub fn command() -> Command {
        Command::new("install").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationUninstallCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        options: ApplicationDeviceOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl ApplicationUninstallCommand {
    pub fn command() -> Command {
        Command::new("uninstall").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLaunchCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        relaunch: bool = Arg::flag().help("Restart the app. In an Android app instance, recreate the activities in the same process."),
        arguments: Vec<String> = Arg::option().long("arg").parsing(Parsing::Unconditional).help("Argument passed to the app. Repeat as needed."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationLaunchCommand {
    pub fn command() -> Command {
        Command::new("launch").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationActivateCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationActivateCommand {
    pub fn command() -> Command {
        Command::new("activate").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationTerminateCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationTerminateCommand {
    pub fn command() -> Command {
        Command::new("terminate").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationResetCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl ApplicationResetCommand {
    pub fn command() -> Command {
        Command::new("reset").parses::<Self>()
    }
}

arguments! {
    pub struct SendPushCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        title: Option<String> = Arg::option().help("Notification title."),
        body: Option<String> = Arg::option().help("Notification text."),
        data: Option<String> = Arg::option().help("App data as a JSON object of string values."),
        payload: Option<String> = Arg::option().help("APNs or Android JSON, inline or from @file.apns or @file.json. Omit --title, --body and --data."),
        options: ApplicationDeviceOptions,
    }
}

impl SendPushCommand {
    pub fn command() -> Command {
        Command::new("send-push")
            .about("Send a simulated push to an iOS Simulator app or a debuggable Android app with Firebase Cloud Messaging.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct OpenNotificationsCommand {
        options: ApplicationDeviceOptions,
    }
}

impl OpenNotificationsCommand {
    pub fn command() -> Command {
        Command::new("open-notifications")
            .about("Open the Android notification shade. Use snapshot and tap with --app com.android.systemui.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationOpenURLCommand {
        value: String = Arg::argument().help("Absolute URL to open on the device."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationOpenURLCommand {
    pub fn command() -> Command {
        Command::new("open-url").parses::<Self>()
    }
}

arguments! {
    /// The icon the device shows for an application.
    pub struct ApplicationIconCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        output: Option<String> = Arg::option().help("Write the icon image to this file."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationIconCommand {
    pub fn command() -> Command {
        Command::new("icon").about("Read an application's icon; with --output, save the image.").parses::<Self>()
    }
}

/// Deep links saved per application, shared by every device.
pub struct ApplicationLinksCommand;

impl ApplicationLinksCommand {
    pub fn command() -> Command {
        Command::new("links")
            .about("List, save, or delete the deep links saved for an application.")
            .subcommand(ApplicationLinksCommandList::command())
            .subcommand(ApplicationLinksCommandSave::command())
            .subcommand(ApplicationLinksCommandDelete::command())
    }
}

arguments! {
    pub struct ApplicationLinksCommandList {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandList {
    pub fn command() -> Command {
        Command::new("list").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLinksCommandSave {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        name: String = Arg::option().help("Link name."),
        url: String = Arg::option().help("Absolute URL, including its scheme."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandSave {
    pub fn command() -> Command {
        Command::new("save").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationLinksCommandDelete {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        link_id: String = Arg::argument().help("Link ID, as listed."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ApplicationLinksCommandDelete {
    pub fn command() -> Command {
        Command::new("delete").parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationClearDataCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
        confirmation: TrailConfirmationOptions,
    }
}

impl ApplicationClearDataCommand {
    pub fn command() -> Command {
        Command::new("clear-data")
            .about("Quit the application and erase its data; it stays installed and closed.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationInfoCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        data_size: bool = Arg::flag().help("Also measure the application's data (walks every file)."),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationInfoCommand {
    pub fn command() -> Command {
        Command::new("info")
            .about("Show an installed application's details: dates, technology, minimum OS, sizes.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ApplicationExportCommand {
        application_id: String = Arg::argument().help(help::APPLICATION_IDENTIFIER),
        destination: String = Arg::argument().help(concat!("Destination folder on ", this_host!(), "; created when missing.")),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about(concat!(
                "Copy the installed application to a folder on ",
                this_host!(),
                " (.app on iOS, APKs on Android)."
            ))
            .parses::<Self>()
    }
}

arguments! {
    /// Opens the app's data folder in Finder, as the Desktop does. Only an iOS Simulator app keeps
    /// its data on this Mac.
    pub struct ApplicationOpenDataCommand {
        application_id: Option<String> = Arg::argument().help(help::APPLICATION_IDENTIFIER_OMIT_TO),
        options: ApplicationDeviceOptions,
    }
}

impl ApplicationOpenDataCommand {
    pub fn command() -> Command {
        Command::new("open-data")
            .about("Open the application's data folder in Finder (iOS Simulator).")
            .parses::<Self>()
    }
}

fn receipt_result(
    output: &TrailCommandOutput<'_>,
    command: &str,
    json: bool,
    receipt: &ApplicationOperationReceipt,
) -> Operation {
    let brief = ApplicationBrief::from(receipt);
    output.success(command, &brief, json, &brief_text(&brief))
}

/// `launch completed com.example.app`: the operation and the application it named. A receipt that
/// came back means it completed.
fn brief_text(brief: &ApplicationBrief) -> String {
    let mut words = vec![brief.operation.as_str(), "completed"];
    words.extend(brief.app.as_deref());
    words.join(" ")
}

#[async_trait]
impl TrailRun for ApplicationSelectCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = environment.applications().select(&selected, &self.application_id).await?;
            receipt_result(&output, "app.select", self.options.json, &receipt)
        }
        .await;
        output.finish("app.select", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationActivateCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = environment.applications().activate(&selected, self.application_id.as_deref()).await?;
            receipt_result(&output, "app.activate", self.options.json, &receipt)
        }
        .await;
        output.finish("app.activate", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationTerminateCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = environment.applications().terminate(&selected, self.application_id.as_deref()).await?;
            receipt_result(&output, "app.terminate", self.options.json, &receipt)
        }
        .await;
        output.finish("app.terminate", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationClearDataCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.applications().clear_data(&selected, self.application_id.as_deref()),
            )
            .await?;
            receipt_result(&output, "app.clear-data", self.options.json, &receipt)
        }
        .await;
        output.finish("app.clear-data", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationLaunchCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = {
                let options = ApplicationLaunchOptions { relaunch: self.relaunch, arguments: self.arguments.clone() };
                environment.applications().launch(&selected, self.application_id.as_deref(), options).await?
            };
            receipt_result(&output, "app.launch", self.options.json, &receipt)
        }
        .await;
        output.finish("app.launch", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationUninstallCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.applications().uninstall(&selected, &self.application_id),
            )
            .await?;
            receipt_result(&output, "app.uninstall", self.options.json, &receipt)
        }
        .await;
        output.finish("app.uninstall", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationResetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.applications().reset(&selected, self.application_id.as_deref()),
            )
            .await?;
            receipt_result(&output, "app.reset", self.options.json, &receipt)
        }
        .await;
        output.finish("app.reset", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SendPushCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if self.payload.is_some() && (self.title.is_some() || self.body.is_some() || self.data.is_some()) {
            return Err(CommandFailure::Usage("Use --payload without --title, --body or --data.".into()));
        }
        let payload = if let Some(source) = self.payload {
            let text = match source.strip_prefix('@') {
                Some("") => return Err(CommandFailure::Usage("Provide a file name after @.".into())),
                Some(path) => {
                    read_text_file(path, environment).map_err(|error| CommandFailure::Usage(error.message))?
                }
                None => source,
            };
            Some(serde_json::from_str(&text).map_err(|_| {
                CommandFailure::Usage("--payload expects a JSON object or @file.apns or @file.json.".into())
            })?)
        } else {
            None
        };
        let data = self
            .data
            .as_deref()
            .map(serde_json::from_str)
            .transpose()
            .map_err(|_| CommandFailure::Usage("--data expects a JSON object with string values.".to_owned()))?;
        let action = trail_client::NotificationAction::SendPush {
            application_id: self.application_id,
            title: self.title,
            body: self.body,
            data,
            payload,
        };
        notification_result(environment, self.options, "app.send-push", action).await
    }
}

#[async_trait]
impl TrailRun for OpenNotificationsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        notification_result(
            environment,
            self.options,
            "devices.open-notifications",
            trail_client::NotificationAction::OpenNotifications,
        )
        .await
    }
}

async fn notification_result(
    environment: &dyn CommandEnvironment,
    options: ApplicationDeviceOptions,
    command: &str,
    action: trail_client::NotificationAction,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let device = select_device(options.device.as_deref(), environment)?;
        let receipt = environment.applications().perform_notification(&device, action).await?;
        output.success(command, &receipt, options.json, &receipt.text())
    }
    .await;
    output.finish(command, options.json, outcome)
}

#[async_trait]
impl TrailRun for ApplicationOpenURLCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if !has_url_scheme(&self.value) {
            return Err(CommandFailure::Usage("URL must be absolute and include a scheme.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let receipt = environment.applications().open_url(&selected, &self.value).await?;
            receipt_result(&output, "app.open-url", self.options.json, &receipt)
        }
        .await;
        output.finish("app.open-url", self.options.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationInstallCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let artifact = standardized_path(&self.path, &environment.current_directory());
            let applications = environment.applications();
            let install = applications.install(&selected, &artifact);
            if !self.launch {
                let receipt = install.await?;
                return receipt_result(&output, "app.install", json, &receipt);
            }
            let result = ApplicationInstallLaunch::perform(install, |application_id| {
                let selected = &selected;
                async move {
                    applications.launch(selected, Some(&application_id), ApplicationLaunchOptions::default()).await
                }
            })
            .await?;
            // The install has no brief of its own: a launch that came back means it completed,
            // and the launch names the application.
            receipt_result(&output, "app.install", json, &result.launch)
        }
        .await;
        output.finish("app.install", json, outcome)
    }
}

/// One app of `trail app list --details`: its details, or why they could not be read.
#[derive(Serialize)]
struct ApplicationListDetailsEntry {
    #[serde(rename = "applicationID")]
    application_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    details: Option<ApplicationDetails>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

#[async_trait]
impl TrailRun for ApplicationListCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result = environment.applications().list(&selected).await?;
            if self.details {
                // One app that cannot be read (uninstalled meanwhile) never hides the others.
                let mut entries = Vec::new();
                for application in result.applications.iter().filter(|application| !application.is_system) {
                    let id = application.application_id.clone();
                    let entry = match environment.applications().details(&selected, Some(&id), false).await {
                        Ok(read) => {
                            ApplicationListDetailsEntry { application_id: id, details: Some(read), error: None }
                        }
                        Err(error) => ApplicationListDetailsEntry {
                            application_id: id,
                            details: None,
                            error: Some(error.message),
                        },
                    };
                    entries.push(entry);
                }
                let human = if entries.is_empty() {
                    "No user applications installed.".to_owned()
                } else {
                    entries
                        .iter()
                        .map(|entry| {
                            entry.details.as_ref().map_or_else(
                                || {
                                    format!(
                                        "{}\tunreadable: {}",
                                        entry.application_id,
                                        entry.error.as_deref().unwrap_or("")
                                    )
                                },
                                application_details_text,
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("\n\n")
                };
                return output.success("app.list", &entries, json, &human);
            }
            let human = if result.applications.is_empty() {
                "No applications installed.".to_owned()
            } else {
                result
                    .applications
                    .iter()
                    .map(|application| {
                        let marker = if result.selected_application_id.as_ref() == Some(&application.application_id) {
                            "*"
                        } else {
                            " "
                        };
                        let kind = if application.is_system { "system" } else { "user" };
                        // Version as people read it: `1.0 (1)`, the build in parentheses.
                        let version = version_text(application.version.as_deref(), application.build.as_deref());
                        let column = if version.is_empty() { version } else { format!("\t{version}") };
                        format!("{marker}\t{}\t{kind}\t{}{column}", application.application_id, application.name)
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            };
            // The text is already one line per app; the brief drops the bundle path from the JSON.
            output.success("app.list", &ApplicationListBrief::from(&result), json, &human)
        }
        .await;
        output.finish("app.list", json, outcome)
    }
}

fn version_text(version: Option<&str>, build: Option<&str>) -> String {
    let build = build.map(|build| format!("({build})"));
    version.into_iter().chain(build.as_deref()).collect::<Vec<_>>().join(" ")
}

pub(crate) fn application_context_text(context: &ApplicationContextSnapshot) -> String {
    let focused = match context.surface {
        ApplicationContextSurface::Application => context.surface_application_id.as_deref().unwrap_or("unknown"),
        ApplicationContextSurface::Home => "Home Screen",
        ApplicationContextSurface::SystemUi => "system UI",
        ApplicationContextSurface::Unknown => "unknown",
    };
    let mut lines = vec![format!("Focused:\t{focused}")];
    let visible = context
        .visible_application_ids
        .clone()
        .unwrap_or_else(|| context.surface_application_id.iter().cloned().collect());
    if !visible.is_empty() {
        lines.push(format!("On screen:\t{}", visible.join(", ")));
    }
    if let Some(selected) = &context.selected_application_id {
        let presence = context.application_presence.as_ref().map_or("unknown", |found| found.presence.as_str());
        lines.push(format!("Selected:\t{selected} ({presence})"));
    }
    lines.push(format!("Device:\t{}", context.device_id));
    lines.join("\n")
}

#[async_trait]
impl TrailRun for ApplicationContextCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result = environment.applications().context(&selected).await?;
            let brief = ApplicationFrontBrief::from(&result);
            output.success("app.context", &brief, json, &application_context_text(&result))
        }
        .await;
        output.finish("app.context", json, outcome)
    }
}

pub(crate) fn application_details_text(details: &ApplicationDetails) -> String {
    let application = &details.application;
    let mut lines = vec![format!("{}\t{}", application.name, application.application_id)];
    let version = version_text(application.version.as_deref(), application.build.as_deref());
    if !version.is_empty() {
        lines.push(format!("Version:\t{version}"));
    }
    if let Some(at) = details.installed_at {
        lines.push(format!("Installed:\t{}", local_date_time_text(at)));
    }
    if let Some(at) = details.updated_at {
        lines.push(format!("Updated:\t{}", local_date_time_text(at)));
    }
    if let Some(minimum) = &details.minimum_os_version {
        lines.push(format!("Minimum OS:\t{minimum}"));
    }
    if let Some(target) = &details.target_sdk_version {
        lines.push(format!("Target SDK:\t{target}"));
    }
    if let Some(compile) = &details.compile_sdk_version {
        lines.push(format!("Compile SDK:\t{compile}"));
    }
    if let Some(xcode) = &details.xcode_version {
        let build = details.xcode_build.as_ref().map(|build| format!(" ({build})")).unwrap_or_default();
        lines.push(format!("Xcode:\t{xcode}{build}"));
    }
    if let Some(build_type) = details.build_type {
        let mut name = build_type.as_str().to_owned();
        if let Some(first) = name.get_mut(..1) {
            first.make_ascii_uppercase();
        }
        lines.push(format!("Build type:\t{name}"));
    }
    if let Some(reason) = details.push_unavailable_reason.as_deref() {
        let remedy = match reason {
            "push_requires_simulator" => "Use an iOS Simulator or send through APNs.",
            "push_requires_debug" => "Install a debuggable build of the app.",
            "push_requires_firebase" => "Install a build with Firebase Cloud Messaging enabled.",
            _ => "This app cannot receive a simulated push.",
        };
        lines.push(format!("Simulated push unavailable. {remedy}"));
    }
    if !details.url_schemes.is_empty() {
        lines.push(format!("URL schemes:\t{}", details.url_schemes.join(", ")));
    }
    if !details.link_domains.is_empty() {
        lines.push(format!("Link domains:\t{}", details.link_domains.join(", ")));
    }
    if let Some(size) = details.bundle_size_bytes {
        lines.push(format!("App size:\t{}", file_byte_count(size, "kB")));
    }
    if let Some(size) = details.data_size_bytes {
        lines.push(format!("Data size:\t{}", file_byte_count(size, "kB")));
    }
    if let Some(path) = &details.data_container_path {
        lines.push(format!("Data folder:\t{path}"));
    }
    lines.join("\n")
}

#[async_trait]
impl TrailRun for ApplicationInfoCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result =
                environment.applications().details(&selected, self.application_id.as_deref(), self.data_size).await?;
            let brief = ApplicationInfoBrief::from(&result);
            output.success("app.info", &brief, json, &application_details_text(&result))
        }
        .await;
        output.finish("app.info", json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationExportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let destination = export_destination(&self.destination, environment);
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result = environment.applications().export(&selected, Some(&self.application_id), &destination).await?;
            output.success("app.export", &result, json, &result.files.join("\n"))
        }
        .await;
        output.finish("app.export", json, outcome)
    }
}

/// The export folder, with a leading `~` standing for the home folder.
fn export_destination(destination: &str, environment: &dyn CommandEnvironment) -> PathBuf {
    let home = || environment.variable("HOME").or_else(|| environment.variable("USERPROFILE"));
    let expanded = match destination.strip_prefix('~') {
        Some(rest) if rest.is_empty() || rest.starts_with(std::path::is_separator) => {
            home().map(|home| format!("{home}{rest}"))
        }
        _ => None,
    };
    standardized_path(expanded.as_deref().unwrap_or(destination), &environment.current_directory())
}

/// Shows the folder in Finder. Only a Mac keeps an application's data where it can be opened.
async fn open_folder(path: &str) -> TrailClientResult<()> {
    let refused = || {
        TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            format!("Finder could not open the data folder at {path}."),
        )
    };
    #[cfg(target_os = "macos")]
    {
        use trail_logging::{Area, LogValue, Logger};
        static LOG: Logger = Logger::new(Area::Cli, "applications");

        let status = tokio::process::Command::new("/usr/bin/open").arg(path).status().await.map_err(|error| {
            LOG.debug("Could not start the folder opener.", &[("error", LogValue::private(error))]);
            refused()
        })?;
        if status.success() { Ok(()) } else { Err(refused()) }
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err(refused())
    }
}

#[async_trait]
impl TrailRun for ApplicationOpenDataCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result = environment.applications().details(&selected, self.application_id.as_deref(), false).await?;
            let Some(path) = &result.data_container_path else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    concat!(
                        "This application's data is not on ",
                        this_host!(),
                        "; only iOS Simulator apps keep it here."
                    ),
                )
                .into());
            };
            open_folder(path).await?;
            output.success("app.open_data", &result, json, path)
        }
        .await;
        output.finish("app.open_data", json, outcome)
    }
}

#[derive(Serialize)]
struct ApplicationIconOutput<'a> {
    icon: &'a ApplicationIconSummary,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<&'a str>,
}

#[async_trait]
impl TrailRun for ApplicationIconCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let json = self.options.json;
        let id = &self.application_id;
        let outcome: Operation = async {
            let selected = select_device(self.options.device.as_deref(), environment)?;
            let result = environment.applications().icon(&selected, id).await?;
            let summary = ApplicationIconSummary::from(&result.descriptor);
            let reason = summary.unavailable_reason.map(|reason| reason.as_str());
            let mut written = None;
            if let Some(destination) = &self.output {
                let Some(data) = &result.data else {
                    let mut error = TrailClientError::new(
                        TrailClientErrorCode::CapabilityUnavailable,
                        format!("{id} has no icon image."),
                    );
                    error.details = vec![TrailErrorDetail::new("reason", reason.unwrap_or("unknown"))];
                    return Err(error.into());
                };
                let path = standardized_path(destination, &environment.current_directory());
                environment.write_file(data, &path, self.force)?;
                written = Some(path.display().to_string());
            }
            let human = if let Some(path) = &written {
                format!("Wrote the icon of {id} ({} bytes) to {path}.", summary.byte_count)
            } else if summary.available {
                let media = summary.media_type.as_deref().unwrap_or("image");
                format!("{id} has a {media} icon of {} bytes.", summary.byte_count)
            } else {
                format!("{id} has no icon: {}.", reason.unwrap_or("unknown"))
            };
            let payload = ApplicationIconOutput { icon: &summary, path: written.as_deref() };
            output.success("app.icon", &payload, json, &human)
        }
        .await;
        output.finish("app.icon", json, outcome)
    }
}

fn saved_deep_links_text(links: &SavedDeepLinkCollection) -> String {
    if links.links.is_empty() {
        return format!("No deep links saved for {}.", links.application_id);
    }
    links.links.iter().map(|link| format!("{}\t{}\t{}", link.id, link.name, link.url)).collect::<Vec<_>>().join("\n")
}

#[async_trait]
impl TrailRun for ApplicationLinksCommandList {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let links = environment.applications().saved_deep_links(&self.application_id).await?;
            output.success("app.links.list", &links, self.json, &saved_deep_links_text(&links))
        }
        .await;
        output.finish("app.links.list", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationLinksCommandSave {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        if !has_url_scheme(&self.url) {
            return Err(CommandFailure::Usage("--url must be absolute and include a scheme.".to_owned()));
        }
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let links = environment.applications().save_deep_link(&self.application_id, &self.name, &self.url).await?;
            let human = format!("Saved {}.\n{}", self.name, saved_deep_links_text(&links));
            output.success("app.links.save", &links, self.json, &human)
        }
        .await;
        output.finish("app.links.save", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ApplicationLinksCommandDelete {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let deletion = environment.applications().delete_deep_link(&self.application_id, &self.link_id).await?;
            let human = if deletion.deleted {
                format!("Deleted {}.", self.link_id)
            } else {
                format!("No link {} was saved.", self.link_id)
            };
            output.success("app.links.delete", &deletion, self.json, &human)
        }
        .await;
        output.finish("app.links.delete", self.json, outcome)
    }
}
