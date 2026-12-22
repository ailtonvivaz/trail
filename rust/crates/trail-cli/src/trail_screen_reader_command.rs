use async_trait::async_trait;
use serde_json::Value;
use trail_api as api;
use trail_args::{Arg, arg_enum, arguments};
use trail_base::TrailErrorDetail;
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    NormalizedPoint, ScreenReaderCommand, ScreenReaderCommandResult, ScreenReaderCursor, ScreenReaderCursorTarget,
    ScreenReaderReadKind, ScreenReaderReadResult, ScreenReaderSpeechRate, ScreenReaderSpeechRateScale,
    ScreenReaderState,
};

use crate::environment::CommandEnvironment;
use crate::*;

arg_enum! {
    pub enum ScreenReaderCommandGroupCaptionPanelChoice {
        On = "on",
        Off = "off",
    }
}

pub struct ScreenReaderCommandGroup;

impl ScreenReaderCommandGroup {
    pub fn command() -> Command {
        Command::new("screen-reader")
            .about("Drive the device's screen reader (VoiceOver, TalkBack) and read its cursor and speech.")
            .discussion("Commands: next, previous, first, last, activate, longPress, rotorNext, rotorPrevious, rotorDown, rotorUp, scrollUp, scrollDown, scrollLeft, scrollRight, escape, magicTap. Trail never turns the reader on or off by itself; what it changed is restored on `off`.")
            .subcommand(ScreenReaderCommandGroupStatus::command())
            .subcommand(ScreenReaderCommandGroupOn::command())
            .subcommand(ScreenReaderCommandGroupOff::command())
            .subcommand(ScreenReaderCommandGroupRate::command())
            .subcommand(ScreenReaderCommandGroupCaptionPanel::command())
            .subcommand(ScreenReaderCommandGroupDo::command())
            .subcommand(ScreenReaderCommandGroupMove::command())
            .subcommand(ScreenReaderCommandGroupRead::command())
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupCommon {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupStatus {
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupStatus {
    pub fn command() -> Command {
        Command::new("status").about("Is the reader on, and which.").parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupOn {
        common: ScreenReaderCommandGroupCommon,
        confirmation: TrailConfirmationOptions,
    }
}

impl ScreenReaderCommandGroupOn {
    pub fn command() -> Command {
        Command::new("on").about("Turn the reader on.").parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupOff {
        common: ScreenReaderCommandGroupCommon,
        confirmation: TrailConfirmationOptions,
    }
}

impl ScreenReaderCommandGroupOff {
    pub fn command() -> Command {
        Command::new("off").about("Turn the reader off and restore what Trail changed.").parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupCaptionPanel {
        choice: Option<ScreenReaderCommandGroupCaptionPanelChoice> = Arg::argument().help("on shows the panel, off hides it. Omit to read it."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupCaptionPanel {
    pub fn command() -> Command {
        Command::new("caption-panel")
            .about("Read whether the reader shows what it says on the screen, or show or hide its caption panel.")
            .discussion("The reader's own caption panel is a strip at the bottom of the screen with what it says (VoiceOver on the iOS Simulator). It shows in screenshots and videos. It is the person's preference: Trail never restores it when the reader goes off.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupRate {
        value: Option<String> = Arg::argument().help("The new rate in the reader's scale (\"60\", \"60%\", \"1.5\", \"1.5x\"). Omit to read it."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupRate {
    pub fn command() -> Command {
        Command::new("rate")
            .about("Read the reader's speech rate, or set it with a value.")
            .discussion("The value is in the reader's own scale: VoiceOver in percent of its slider (0-100, 50 is the default and 100 the fastest), TalkBack as a multiple of the normal rate (1 is normal). `trail screen-reader rate` prints the scale and range the device offers. It is the person's preference: Trail never restores it when the reader goes off.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupDo {
        name: String = Arg::argument().help("The command."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupDo {
    pub fn command() -> Command {
        Command::new("do")
            .about("Run one command of the reader's family (next, previous, activate, rotorNext, scrollDown…).")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupMove {
        element: Option<String> = Arg::option().help("The accessibility tree's id (e12) or an accessibility identifier."),
        x: Option<f64> = Arg::option().help("Normalized x (0...1); with --y."),
        y: Option<f64> = Arg::option().help("Normalized y (0...1); with --x."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupMove {
    pub fn command() -> Command {
        Command::new("move")
            .about("Move the reader's cursor to an element (tree id or accessibility identifier) or a point.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenReaderCommandGroupRead {
        what: String = Arg::argument().help("cursor, speech or announcements."),
        since: Option<u64> = Arg::option().help("Only what came after this mark (the `next` of the previous read)."),
        common: ScreenReaderCommandGroupCommon,
    }
}

impl ScreenReaderCommandGroupRead {
    pub fn command() -> Command {
        Command::new("read").about("Read the reader's cursor, its speech, or the app's announcements.").parses::<Self>()
    }
}

fn field_error(code: TrailClientErrorCode, message: impl Into<String>, key: &str, value: &str) -> TrailClientError {
    let mut error = TrailClientError::new(code, message);
    error.details = vec![TrailErrorDetail::new(key, value)];
    error
}

/// "VoiceOver speech rate 50% (0-100%, default 50%)".
pub(crate) fn screen_reader_speech_rate_description(
    rate: &ScreenReaderSpeechRate,
    state: &ScreenReaderState,
) -> String {
    format!(
        "{} speech rate {} ({} to {}, default {})",
        state.display_name(),
        rate.summary(),
        rate.with(rate.minimum).summary(),
        rate.with(rate.maximum).summary(),
        rate.with(rate.default_value).summary()
    )
}

/// A rate as typed: a number, optionally ending in "%" (percent) or "x"/"×" (multiplier). The
/// suffix is never converted: it must match the reader's own scale.
pub(crate) fn parse_speech_rate(text: &str) -> TrailClientResult<(f64, Option<ScreenReaderSpeechRateScale>)> {
    let trimmed = text.trim_matches(|c: char| c.is_whitespace() && !matches!(c, '\n' | '\r'));
    let (number, scale) = if let Some(number) = trimmed.strip_suffix('%') {
        (number, Some(ScreenReaderSpeechRateScale::Percent))
    } else if let Some(number) = trimmed.strip_suffix(['x', 'X', '×']) {
        (number, Some(ScreenReaderSpeechRateScale::Multiplier))
    } else {
        (trimmed, None)
    };
    match number.replace(',', ".").parse::<f64>() {
        Ok(value) if value.is_finite() => Ok((value, scale)),
        _ => Err(field_error(
            TrailClientErrorCode::InvalidArgument,
            format!("The speech rate '{text}' is not a number. Example: 60 (VoiceOver) or 1.5 (TalkBack)."),
            "field",
            "speechRate",
        )),
    }
}

fn cursor_text(cursor: &ScreenReaderCursor) -> String {
    [cursor.label.as_deref(), cursor.element_id.as_deref()].into_iter().flatten().collect::<Vec<_>>().join(" · ")
}

pub(crate) fn screen_reader_receipt_description(receipt: &ScreenReaderCommandResult) -> String {
    let command = receipt.command.map_or("move", |command| command.as_str());
    let mut lines =
        vec![format!("{command} via {} in {} ms", receipt.path.as_str(), receipt.elapsed_milliseconds.round() as i64)];
    if let Some(cursor) = &receipt.cursor {
        lines.push(format!("cursor: {}", cursor_text(cursor)));
        if let Some(rotor) = &cursor.rotor {
            lines.push(format!("rotor: {rotor}"));
        }
    }
    lines.extend(receipt.utterances.iter().map(|utterance| format!("said: {}", utterance.summary_text())));
    if let Some(warning) = receipt.no_effect_warning() {
        lines.push(format!("warning: {warning}"));
    }
    lines.join("\n")
}

pub(crate) fn screen_reader_read_description(result: &ScreenReaderReadResult) -> String {
    let next = result.next.map(|next| format!("\nnext: {next}")).unwrap_or_default();
    match result.read {
        ScreenReaderReadKind::Cursor => {
            let Some(cursor) = &result.cursor else { return "No element under the reader's focus.".to_owned() };
            let rotor = cursor.rotor.as_ref().map(|rotor| format!("\nrotor: {rotor}")).unwrap_or_default();
            format!("{}{rotor}", cursor_text(cursor))
        }
        ScreenReaderReadKind::Speech => {
            let mut lines: Vec<String> = result
                .utterances
                .iter()
                .flatten()
                .map(|utterance| {
                    let group = utterance.group.as_ref().map(|group| format!(" {group}")).unwrap_or_default();
                    format!("[{}]{group}: {}", utterance.mark, utterance.summary_text())
                })
                .collect();
            if lines.is_empty() {
                lines.push("Nothing spoken.".to_owned());
            }
            format!("{}{next}", lines.join("\n"))
        }
        ScreenReaderReadKind::Announcements => {
            let mut lines: Vec<String> = result
                .announcements
                .iter()
                .flatten()
                .map(|found| {
                    let priority = found.priority.as_ref().map(|priority| format!(" · {priority}")).unwrap_or_default();
                    format!("[{}] {}{priority}: {}", found.mark, found.kind, found.text)
                })
                .collect();
            if lines.is_empty() {
                lines.push("No announcements.".to_owned());
            }
            format!("{}{next}", lines.join("\n"))
        }
    }
}

async fn run_state(
    common: &ScreenReaderCommandGroupCommon,
    enabled: Option<bool>,
    command: &str,
    confirm: bool,
    environment: &dyn CommandEnvironment,
) -> Result<(), CommandFailure> {
    let output = TrailCommandOutput::new(environment);
    let outcome: Operation = async {
        let selected = select_device(common.device.as_deref(), environment)?;
        let result =
            TrailCallConfirmation::confirmed(confirm, environment.screen_reader().state(&selected, enabled)).await?;
        output.success(command, &result, common.json, &result.state.summary())
    }
    .await;
    output.finish(command, common.json, outcome)
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupStatus {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_state(&self.common, None, "screen-reader.status", false, environment).await
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupOn {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_state(&self.common, Some(true), "screen-reader.on", self.confirmation.confirm, environment).await
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupOff {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        run_state(&self.common, Some(false), "screen-reader.off", self.confirmation.confirm, environment).await
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupCaptionPanel {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "screen-reader.caption-panel";
        let output = TrailCommandOutput::new(environment);
        let json = self.common.json;
        let outcome: Operation = async {
            let selected = select_device(self.common.device.as_deref(), environment)?;
            let reader = environment.screen_reader();
            let result = match self.choice {
                Some(choice) => {
                    reader
                        .set_caption_panel(&selected, choice == ScreenReaderCommandGroupCaptionPanelChoice::On)
                        .await?
                }
                None => reader.state(&selected, None).await?,
            };
            let Some(panel) = result.caption_panel else {
                return Err(field_error(
                    TrailClientErrorCode::CapabilityUnavailable,
                    "This device's screen reader has no caption panel Trail can show or hide.",
                    "reader",
                    result.state.reader.as_str(),
                )
                .into());
            };
            let shown = if panel { "on" } else { "off" };
            let human = format!("{} caption panel {shown}", result.state.display_name());
            output.success(COMMAND, &result, json, &human)
        }
        .await;
        output.finish(COMMAND, json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupRate {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "screen-reader.rate";
        let requested = self
            .value
            .as_deref()
            .map(parse_speech_rate)
            .transpose()
            .map_err(|error| refused_before_running(environment, &error))?;
        let output = TrailCommandOutput::new(environment);
        let json = self.common.json;
        let outcome: Operation = async {
            let selected = select_device(self.common.device.as_deref(), environment)?;
            let reader = environment.screen_reader();
            if let Some((_, Some(scale))) = requested {
                // A suffix names a scale: refuse it when the reader keeps the other one.
                let current = reader.state(&selected, None).await?;
                if let Some(rate) = &current.speech_rate
                    && rate.scale != scale
                {
                    return Err(field_error(
                        TrailClientErrorCode::InvalidArgument,
                        format!(
                            "{} keeps its speech rate as a {}, not a {}. Example: {}.",
                            current.state.display_name(),
                            rate.scale.as_str(),
                            scale.as_str(),
                            rate.with(rate.default_value).summary()
                        ),
                        "field",
                        "speechRate",
                    )
                    .into());
                }
            }
            let result = match requested {
                Some((value, _)) => reader.set_speech_rate(&selected, value).await?,
                None => reader.state(&selected, None).await?,
            };
            let Some(rate) = &result.speech_rate else {
                return Err(field_error(
                    TrailClientErrorCode::CapabilityUnavailable,
                    "This device cannot read or set the screen reader's speech rate.",
                    "reader",
                    result.state.reader.as_str(),
                )
                .into());
            };
            output.success(COMMAND, &result, json, &screen_reader_speech_rate_description(rate, &result.state))
        }
        .await;
        output.finish(COMMAND, json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupDo {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "screen-reader.do";
        let Some(command) = ScreenReaderCommand::from_raw(&self.name) else {
            let known = ScreenReaderCommand::ALL.iter().map(|command| command.as_str()).collect::<Vec<_>>().join(", ");
            let error = field_error(
                TrailClientErrorCode::InvalidArgument,
                format!("Unknown screen reader command '{}'. Use one of: {known}.", self.name),
                "field",
                "command",
            );
            return Err(refused_before_running(environment, &error));
        };
        let output = TrailCommandOutput::new(environment);
        let json = self.common.json;
        let outcome: Operation = async {
            let selected = select_device(self.common.device.as_deref(), environment)?;
            let wire: api::ScreenReaderCommand =
                serde_json::from_value(Value::from(command.as_str())).map_err(CommandError::unexpected)?;
            let receipt = environment.screen_reader().command(&selected, wire).await?;
            output.success(COMMAND, &receipt, json, &screen_reader_receipt_description(&receipt))
        }
        .await;
        output.finish(COMMAND, json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupMove {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "screen-reader.move";
        let target = match (&self.element, self.x, self.y) {
            (Some(id), None, None) => Ok(ScreenReaderCursorTarget::Element { id: id.clone() }),
            (None, Some(x), Some(y)) => {
                NormalizedPoint::new(x, y).map(ScreenReaderCursorTarget::Point).map_err(client_error)
            }
            _ => Err(field_error(
                TrailClientErrorCode::InvalidArgument,
                "Give either --element or both --x and --y.",
                "field",
                "moveTo",
            )),
        }
        .map_err(|error| refused_before_running(environment, &error))?;
        let output = TrailCommandOutput::new(environment);
        let json = self.common.json;
        let outcome: Operation = async {
            let selected = select_device(self.common.device.as_deref(), environment)?;
            let receipt = environment.screen_reader().move_cursor(&selected, target).await?;
            output.success(COMMAND, &receipt, json, &screen_reader_receipt_description(&receipt))
        }
        .await;
        output.finish(COMMAND, json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScreenReaderCommandGroupRead {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "screen-reader.read";
        let kind = match ScreenReaderReadKind::from_raw(&self.what) {
            Some(ScreenReaderReadKind::Cursor) => api::ScreenReaderReadKind::Cursor,
            Some(ScreenReaderReadKind::Speech) => api::ScreenReaderReadKind::Speech,
            Some(ScreenReaderReadKind::Announcements) => api::ScreenReaderReadKind::Announcements,
            None => {
                let error = field_error(
                    TrailClientErrorCode::InvalidArgument,
                    "Read cursor, speech or announcements.",
                    "field",
                    "read",
                );
                return Err(refused_before_running(environment, &error));
            }
        };
        let output = TrailCommandOutput::new(environment);
        let json = self.common.json;
        let outcome: Operation = async {
            let selected = select_device(self.common.device.as_deref(), environment)?;
            let result = environment.screen_reader().read(&selected, kind, self.since).await?;
            output.success(COMMAND, &result, json, &screen_reader_read_description(&result))
        }
        .await;
        output.finish(COMMAND, json, outcome)
    }
}
