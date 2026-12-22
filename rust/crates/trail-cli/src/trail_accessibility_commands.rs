use async_trait::async_trait;
use serde::Serialize;
use trail_api as api;
use trail_args::{Arg, Parsing, arg_enum, arguments};
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    AccessibilityNode, AccessibilitySettingKey, AccessibilitySettingKind, AccessibilitySettingsReadMode,
    AccessibilitySettingsResult, AccessibilityTreeElement, AccessibilityTreeLayer, AccessibilityTreeResult,
    NormalizedPoint,
};

use crate::environment::CommandEnvironment;
use crate::trail_command_output::encoded;
use crate::*;

arg_enum! {
    pub enum AccessibilityTreeDetail {
        Standard = "standard",
        Full = "full",
    }
}

pub struct AccessibilityCommand;

impl AccessibilityCommand {
    pub fn command() -> Command {
        Command::new("accessibility")
            .about("Inspect the VoiceOver-facing accessibility surface.")
            .subcommand(AccessibilityTreeCommand::command())
            .subcommand(AccessibilityHitTestCommand::command())
            .subcommand(AccessibilitySettingsCommand::command())
            .subcommand(AccessibilitySettingSetCommand::command())
            .subcommand(AccessibilitySettingsRestoreCommand::command())
            .subcommand(AccessibilityServiceRestartCommand::command())
    }
}

arguments! {
    pub struct AccessibilitySettingsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        fast: bool = Arg::flag().help("Read only the three fast host-backed settings."),
        snapshot: Option<String> = Arg::option().help("Write the raw restorable snapshot to this file."),
        overwrite: bool = Arg::flag().help("Overwrite the snapshot file if it exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilitySettingsCommand {
    pub fn command() -> Command {
        Command::new("settings")
            .about("Read the device platform's accessibility settings and their current values.")
            .discussion("Lists only the settings the platform has (iOS has no display size; Android has no reduce transparency or button shapes). Values are the platform's own steps: iOS text size XS…XXXL and AX1…AX5; Android text size 0.85x…2x and display size in dpi.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilitySettingSetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        key: String = Arg::option().help("Accessibility setting key."),
        value: String = Arg::option().help("One of the setting's steps, as `accessibility settings` lists them."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilitySettingSetCommand {
    pub fn command() -> Command {
        Command::new("set").about("Apply and confirm one accessibility setting of the device.").parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilitySettingsRestoreCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        from: String = Arg::option().help("Snapshot file path, or - for standard input."),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilitySettingsRestoreCommand {
    pub fn command() -> Command {
        Command::new("restore").about("Restore and confirm a previously saved full settings snapshot.").parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityServiceRestartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl AccessibilityServiceRestartCommand {
    pub fn command() -> Command {
        Command::new("restart-service")
            .about("Restart the accessibility service of a physical iPhone that went silent.")
            .discussion("For a device whose tree answers accessibility_service_unresponsive: kills the iPhone's accessibility daemon (axauditd) and waits for it to answer again. The screen reader and the Accessibility Inspector restart and the screen may be unreadable for a few seconds. Needs your yes for the Session: pass --confirm after reading what the command printed. Any other device fails capability_unavailable.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityTreeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        detail: AccessibilityTreeDetail = Arg::option().help("standard (default) or full.").default_value("standard"),
        app: Option<String> = Arg::option().help("Keep only elements of this bundle identifier or package."),
        include: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Layers to keep beside the lean default: keyboard, offscreen, system (comma or space separated)."),
        output: Option<String> = Arg::option().help("Write the JSON tree to this file instead of printing it."),
        overwrite: bool = Arg::flag().help("Overwrite the output file if it exists."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilityTreeCommand {
    pub fn command() -> Command {
        Command::new("tree")
            .about("Capture the canonical accessibility tree.")
            .discussion("The tree the screen reader exposes, nested, with frames normalized to the screen, one trait list on iOS and Android and the reader's order (readingOrder). For accessibility work; to drive the app, use `trail snapshot`. --detail standard (default) collapses empty wrapper groups and leaves platform names out; full keeps every group and platform name. The tree is lean by default: no keyboard, nothing off screen, no status bar; --include keyboard,offscreen,system brings them back (off-screen elements say which side).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct AccessibilityHitTestCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        x: f64 = Arg::option().help("Normalized horizontal coordinate in 0...1."),
        y: f64 = Arg::option().help("Normalized vertical coordinate in 0...1."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl AccessibilityHitTestCommand {
    pub fn command() -> Command {
        Command::new("hit-test")
            .about("Inspect the accessibility element at one normalized screen point.")
            .parses::<Self>()
    }
}

fn invalid(message: impl Into<String>) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}

/// `--include keyboard,offscreen` or `--include keyboard offscreen`.
pub(crate) fn accessibility_tree_layers(values: &[String]) -> TrailClientResult<Vec<AccessibilityTreeLayer>> {
    let mut layers = Vec::new();
    for name in values.iter().flat_map(|value| value.split(',')).map(str::trim).filter(|name| !name.is_empty()) {
        let layer = AccessibilityTreeLayer::from_raw(name)
            .ok_or_else(|| invalid(format!("Unknown layer \"{name}\": use keyboard, offscreen or system.")))?;
        if !layers.contains(&layer) {
            layers.push(layer);
        }
    }
    Ok(layers)
}

/// One line for a tree written to a file: the counts the printed header would give.
fn tree_file_description(result: &AccessibilityTreeResult, path: &str) -> String {
    let mut line = format!("Wrote {} accessibility elements", result.element_count);
    if let Some(offscreen) = result.offscreen_elements.filter(|count| *count > 0) {
        line += &format!(" ({offscreen} off screen)");
    }
    if let Some(truncation) = &result.truncation {
        line += &format!(", truncated: {truncation}");
    }
    format!("{line} to {path}.")
}

fn quoted(value: &str) -> String {
    format!("\"{}\"", terminal_safe_log_text(value, false))
}

fn labeled(name: &str, value: Option<&str>) -> String {
    value.map(|value| format!(" {name}={}", quoted(value))).unwrap_or_default()
}

/// `[e12 #3] switch label="Wi-Fi" value="1" [checkable checked]`: `#n` is the reading order.
fn element_description(element: &AccessibilityTreeElement) -> String {
    let order = element.reading_order.map(|order| format!(" #{order}")).unwrap_or_default();
    let app = element.application_id.as_ref().map(|app| format!(" app={app}")).unwrap_or_default();
    let covered = element.covered_by.as_ref().map(|by| format!(" covered-by={by}")).unwrap_or_default();
    let traits = if element.traits.is_empty() { String::new() } else { format!(" [{}]", element.traits.join(" ")) };
    format!(
        "[{}{order}] {}{}{}{}{}{traits}{app}{covered}",
        element.id,
        element.role.as_str(),
        labeled("label", element.label.as_deref()),
        labeled("id", element.identifier.as_deref()),
        labeled("value", element.value.as_deref()),
        labeled("hint", element.hint.as_deref()),
    )
}

fn tree_description(result: &AccessibilityTreeResult) -> String {
    let application = result.application_id.as_deref().unwrap_or("unknown app");
    let mut header = format!("{} {application} elements={}", result.platform, result.element_count);
    for (name, count) in [
        ("collapsed", result.collapsed_elements),
        ("offscreen", result.offscreen_elements),
        ("keyboard", result.keyboard_elements),
        ("system", result.system_elements),
    ] {
        if let Some(count) = count {
            header += &format!(" {name}={count}");
        }
    }
    if let Some(filter) = &result.filter {
        header += &format!(" excluded={}", filter.excluded_elements);
    }
    if let Some(truncation) = &result.truncation {
        header += &format!(" truncated={truncation}");
    }
    fn visit(element: &AccessibilityTreeElement, depth: usize, lines: &mut Vec<String>) {
        lines.push(format!("{}{}", "  ".repeat(depth), element_description(element)));
        for child in &element.children {
            visit(child, depth + 1, lines);
        }
    }
    let mut lines = vec![header];
    for element in &result.elements {
        visit(element, 0, &mut lines);
    }
    lines.join("\n")
}

fn node_description(node: &AccessibilityNode) -> String {
    let role = node.role.as_deref().unwrap_or("unknown");
    let secure = if node.secure { " secure=true" } else { "" };
    format!(
        "[{}] {role}{}{}{}{secure}{}",
        node.index,
        labeled("label", node.label.as_deref()),
        labeled("id", node.identifier.as_deref()),
        labeled("value", node.value.as_deref()),
        semantic_flags_description(node.heading, node.checkable, node.checked)
    )
}

fn settings_description(result: &AccessibilitySettingsResult) -> String {
    result
        .settings
        .iter()
        .map(|state| {
            let key = state.key.as_str();
            let Some(value) = &state.value else {
                return format!("{key}=unavailable reason={}", state.reason.as_deref().unwrap_or("unknown"));
            };
            let choice = result
                .catalog
                .iter()
                .find(|descriptor| descriptor.key == state.key)
                .filter(|descriptor| descriptor.kind == AccessibilitySettingKind::Choice);
            match choice {
                Some(descriptor) => format!("{key}={value} values={}", descriptor.accepted_values.join(",")),
                None => format!("{key}={value}"),
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// Writes a result as the JSON file a command was asked for; the destination written.
fn write_result_file<T: Serialize>(
    result: &T,
    file: &str,
    overwrite: bool,
    environment: &dyn CommandEnvironment,
) -> Operation<String> {
    let destination = standardized_path(file, &environment.current_directory());
    let text = pretty_file_json(&encoded(result)?);
    environment.write_file(text.as_bytes(), &destination, overwrite)?;
    Ok(destination.display().to_string())
}

#[async_trait]
impl TrailRun for AccessibilitySettingsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.settings";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            if self.fast && self.snapshot.is_some() {
                return Err(invalid("A restorable snapshot requires a full settings read; remove --fast.").into());
            }
            let selected = select_device(self.device.as_deref(), environment)?;
            let mode = if self.fast {
                api::AccessibilitySettingsReadMode::Fast
            } else {
                api::AccessibilitySettingsReadMode::Full
            };
            let result = environment.read_accessibility_settings(&selected, mode).await?;
            if let Some(file) = &self.snapshot {
                write_result_file(&result, file, self.overwrite, environment)?;
            }
            output.success(COMMAND, &result, self.json, &settings_description(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AccessibilitySettingSetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.set";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let key = AccessibilitySettingKey::from_raw(&self.key)
                .ok_or_else(|| invalid("Unknown accessibility setting key."))?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.apply_accessibility_setting(&selected, key.into(), &self.value),
            )
            .await?;
            let value = result.current.value.as_deref().unwrap_or("unavailable");
            let human = format!("{}={value}", result.current.key.as_str());
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AccessibilitySettingsRestoreCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.restore";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let data = if self.from == "-" {
                environment.read_standard_input()?
            } else {
                std::fs::read(standardized_path(&self.from, &environment.current_directory()))
                    .map_err(CommandError::unexpected)?
            };
            let snapshot: AccessibilitySettingsResult =
                serde_json::from_slice(&data).map_err(CommandError::unexpected)?;
            if snapshot.mode != AccessibilitySettingsReadMode::Full {
                return Err(invalid("Only a full accessibility settings snapshot can be restored.").into());
            }
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.restore_accessibility_settings(&selected, &snapshot.settings),
            )
            .await?;
            output.success(COMMAND, &result, self.json, &settings_description(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AccessibilityServiceRestartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.restart-service";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.restart_accessibility_service(&selected),
            )
            .await?;
            let elapsed = result.elapsed_milliseconds;
            let human = if result.recovered {
                format!("Accessibility service restarted: answering again after {elapsed} ms.")
            } else {
                format!("Accessibility service restarted but did not answer again within {elapsed} ms.")
            };
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

/// What `--output` prints: where the tree went and enough to know what it holds.
#[derive(Serialize)]
struct AccessibilityTreeFileSummary<'a> {
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    generation: u64,
    platform: &'a str,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    application_id: Option<&'a str>,
    detail: &'a str,
    #[serde(rename = "elementCount")]
    element_count: i64,
    #[serde(rename = "offscreenElements", skip_serializing_if = "Option::is_none")]
    offscreen_elements: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    truncation: Option<&'a str>,
    path: &'a str,
}

#[async_trait]
impl TrailRun for AccessibilityTreeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.tree";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let detail = match self.detail {
                AccessibilityTreeDetail::Standard => api::AccessibilityTreeDetail::Standard,
                AccessibilityTreeDetail::Full => api::AccessibilityTreeDetail::Full,
            };
            let layers: Vec<api::AccessibilityTreeLayer> =
                accessibility_tree_layers(&self.include)?.into_iter().map(Into::into).collect();
            let result =
                environment.capture_accessibility_tree(&selected, detail, self.app.as_deref(), &layers).await?;
            if let Some(file) = &self.output {
                let path = write_result_file(&result, file, self.overwrite, environment)?;
                let summary = AccessibilityTreeFileSummary {
                    device_id: &result.device_id,
                    generation: result.generation,
                    platform: &result.platform,
                    application_id: result.application_id.as_deref(),
                    detail: result.detail.as_str(),
                    element_count: result.element_count,
                    offscreen_elements: result.offscreen_elements,
                    truncation: result.truncation.as_deref(),
                    path: &path,
                };
                return output.success(COMMAND, &summary, self.json, &tree_file_description(&result, &path));
            }
            output.success(COMMAND, &result, self.json, &tree_description(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for AccessibilityHitTestCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "accessibility.hit-test";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let point = NormalizedPoint::new(self.x, self.y)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.accessibility_hit_test(&selected, point).await?;
            let human = result.node.as_ref().map_or_else(|| "No accessibility element.".to_owned(), node_description);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
