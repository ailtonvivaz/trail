use std::path::Path;

use async_trait::async_trait;
use serde::Serialize;
use trail_api as api;
use trail_args::{Arg, arg_enum, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    Capture, CaptureExport, CaptureExportOptions, CaptureListResult, CaptureReference, CaptureSoundAdvice,
    CaptureSoundAdviceSurface,
};
use trail_logging::{Area, LogValue, Logger};

use crate::environment::CommandEnvironment;
use crate::*;

static LOG: Logger = Logger::new(Area::Cli, "screenshot-file");

arg_enum! {
    pub enum CaptureAspect {
        Square = "square",
        Portrait = "portrait",
        FourByFive = "fourByFive",
        Landscape = "landscape",
    }
}

arg_enum! {
    pub enum CaptureCodec {
        Hevc = "hevc",
        H264 = "h264",
    }
}

arg_enum! {
    pub enum CapturePauses {
        Skip = "skip",
        Keep = "keep",
    }
}

arg_enum! {
    pub enum CaptureKind {
        Image = "image",
        Video = "video",
    }
}

pub struct CaptureCommand;

impl CaptureCommand {
    pub fn command() -> Command {
        Command::new("capture")
            .about("Capture the device into the gallery: an image or a video, then list, show, export, import or delete.")
            .discussion("A Capture keeps the screen raw (every panel as its native buffer lies) with how the device was: geometry, fold, the 3D view a client drew and, for a video, a timeline of actions. Frame, background, proportion and touches belong to export, framed or not. The desktop shows the same gallery.")
            .subcommand(CaptureImageCommand::command())
            .subcommand(CaptureVideoCommand::command())
            .subcommand(CaptureListCommand::command())
            .subcommand(CaptureShowCommand::command())
            .subcommand(CaptureImportCommand::command())
            .subcommand(CaptureExportCommand::command())
            .subcommand(CaptureDeleteCommand::command())
            .subcommand(CaptureSettingsCommand::command())
    }
}

arguments! {
    /// How an export looks, the same choices the desktop offers.
    pub struct CaptureExportFlags {
        framed: bool = Arg::flag().inversion().help("The device's frame around the screen (a foldable shows its 3D model).").default_value(true),
        background: Option<String> = Arg::option().help("Behind the device: #RRGGBB, or none (images only)."),
        aspect: Option<CaptureAspect> = Arg::option().help("Proportion: square, portrait (9:16), fourByFive or landscape (16:9)."),
        touches: bool = Arg::flag().inversion().help("A video's touches over the screen.").default_value(true),
        touch_color: Option<String> = Arg::option().help("The touches' color, #RRGGBB."),
        codec: Option<CaptureCodec> = Arg::option().help("A video's codec: hevc (smaller) or h264 (plays everywhere)."),
        captions: bool = Arg::flag().inversion().help("A video's screen reader speech, drawn at the bottom and as subtitles the player can show.").default_value(true),
        pauses: Option<CapturePauses> = Arg::option().help("A video's pauses, where the screen stands still in silence for 2 s or more: skip (default) or keep. Half a second at each end always plays; sound is never cut."),
    }
}

arguments! {
    pub struct CaptureImageCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("The app the image is of (bundle id); else the one focused on screen."),
        output: Option<String> = Arg::option().help("Also export the image to this PNG path."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        style: CaptureExportFlags,
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureImageCommand {
    pub fn command() -> Command {
        Command::new("image")
            .about("Capture the screen into the gallery; with --output, also export it there.")
            .parses::<Self>()
    }
}

pub struct CaptureVideoCommand;

impl CaptureVideoCommand {
    pub fn command() -> Command {
        Command::new("video")
            .about("Record the screen into the gallery until stopped.")
            .subcommand(CaptureVideoStartCommand::command())
            .subcommand(CaptureVideoStopCommand::command())
    }
}

arguments! {
    pub struct CaptureVideoStartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: Option<String> = Arg::option().help("The app the video is of (bundle id); else the one focused on screen."),
        device_sound: Option<CaptureSwitch> = Arg::option().help("on|off: record the device's sound for this video; else the capture settings decide."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureVideoStartCommand {
    pub fn command() -> Command {
        Command::new("start").about("Start recording the device's screen (one video per device).").parses::<Self>()
    }
}

arguments! {
    pub struct CaptureVideoStopCommand {
        capture_id: String = Arg::argument().help("The Capture id `trail capture video start` printed."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureVideoStopCommand {
    pub fn command() -> Command {
        Command::new("stop").about("Stop a video and close its files.").parses::<Self>()
    }
}

arguments! {
    pub struct CaptureListCommand {
        device: Option<String> = Arg::option().help("Only this device's Captures (device ID, short reference or exact name)."),
        kind: Option<CaptureKind> = Arg::option().help("Only images or only videos."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureListCommand {
    pub fn command() -> Command {
        Command::new("list").about("List the gallery, newest first.").parses::<Self>()
    }
}

arguments! {
    pub struct CaptureShowCommand {
        capture: String = Arg::argument().help("A Capture id (or a unique start of one), or the path of a .trailcapture package."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureShowCommand {
    pub fn command() -> Command {
        Command::new("show")
            .about("Show a Capture's files, audio gaps and recent exports by ID or .trailcapture path.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureImportCommand {
        path: String = Arg::argument().help("The path of a .trailcapture package."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureImportCommand {
    pub fn command() -> Command {
        Command::new("import")
            .about("Copy a .trailcapture package into the gallery, keeping its id.")
            .discussion("A package whose id the gallery already holds is not copied; the gallery's is shown.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureExportCommand {
        capture: String = Arg::argument().help("A Capture id (or a unique start of one), or the path of a .trailcapture package."),
        output: Option<String> = Arg::option().help("Copy the export to this path."),
        force: bool = Arg::flag().help(help::REPLACE_AN_EXISTING_OUTPUT),
        style: CaptureExportFlags,
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureExportCommand {
    pub fn command() -> Command {
        Command::new("export")
            .about("Export a Capture: an image as PNG, a video as MP4, framed or not.")
            .discussion("Framed puts the device's frame around the screen (a foldable always shows its 3D model) on the background, in the proportion, with a video's touches. Without --output the file stays beside the gallery, named after the Capture.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CaptureDeleteCommand {
        capture_i_ds: Vec<String> = Arg::argument().required().help("The Capture ids."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CaptureDeleteCommand {
    pub fn command() -> Command {
        Command::new("delete").about("Delete Captures and their files.").parses::<Self>()
    }
}

fn capture_description(capture: &Capture) -> String {
    let mut lines = vec![format!(
        "{}  {}  {}  {}",
        capture.capture_id,
        capture.kind.as_str(),
        capture.phase.as_str(),
        capture.name
    )];
    if let Some(application) = &capture.application_id {
        lines.push(format!("  app {application}"));
    }
    lines.push(format!("  {}", capture.path));
    if let Some(image) = &capture.image {
        lines.push(format!("  {}  {}x{}", image.file, image.width, image.height));
    }
    if let Some(video) = &capture.video {
        let duration = video
            .duration_milliseconds
            .map_or_else(|| "\u{2014}".to_owned(), |duration| format!("{:.1} s", duration as f64 / 1000.0));
        let bytes: i64 = video.segments.iter().map(|segment| segment.byte_count).sum();
        lines.push(format!("  {duration}  {}", file_byte_count(bytes, "KB")));
        lines.push(format!("  sound {}", video.sound.summary()));
        lines.extend(video.interruptions.iter().flatten().map(|interruption| format!("  {}", interruption.summary())));
        for segment in &video.segments {
            lines.push(format!(
                "  {}  {}x{} {}  from {} ms  {} frames",
                segment.file, segment.width, segment.height, segment.codec, segment.start_milliseconds, segment.frames
            ));
        }
    }
    if let Some(preview) = &capture.preview {
        lines.push(format!("  preview {preview}"));
    }
    lines.extend(capture.exports.iter().flatten().map(|receipt| format!("  {}", receipt.summary())));
    lines.join("\n")
}

fn with_sound_advice(mut text: String, advice: Option<&Vec<CaptureSoundAdvice>>) -> String {
    for advice in advice.into_iter().flatten() {
        text += &format!("\n{}", advice.text(CaptureSoundAdviceSurface::Cli));
    }
    text
}

/// A `.trailcapture` package by path (it names one, or holds a `/`), else a gallery id or a unique
/// prefix of one, in any case.
async fn capture_reference(argument: &str, environment: &dyn CommandEnvironment) -> Operation<CaptureReference> {
    if argument.ends_with(".trailcapture") || argument.ends_with(".trailcapture/") || argument.contains('/') {
        let path = standardized_path(argument, &environment.current_directory());
        return Ok(CaptureReference::Path(path.display().to_string()));
    }
    let prefix = argument.to_uppercase();
    if prefix.chars().count() == 26 {
        return Ok(CaptureReference::Id(prefix));
    }
    let captures = environment.list_captures(None, None).await?.captures;
    let mut matches = captures.into_iter().filter(|capture| capture.capture_id.starts_with(&prefix));
    match (matches.next(), matches.next()) {
        (Some(only), None) => Ok(CaptureReference::Id(only.capture_id)),
        (first, _) => {
            let message = if first.is_none() {
                "No Capture id starts with that."
            } else {
                "More than one Capture id starts with that; give more characters."
            };
            Err(field_error(TrailClientErrorCode::InvalidArgument, message, "captureId", argument).into())
        }
    }
}

impl CaptureExportFlags {
    fn options(&self) -> CaptureExportOptions {
        CaptureExportOptions {
            framed: Some(self.framed),
            background: self.background.clone(),
            aspect: self.aspect.and_then(|aspect| trail_client_models::CaptureAspect::from_raw(aspect.as_str())),
            touches: Some(self.touches),
            touch_color: self.touch_color.clone(),
            codec: self.codec.and_then(|codec| trail_client_models::CaptureCodec::from_raw(codec.as_str())),
            captions: Some(self.captions),
            pauses: self.pauses.and_then(|pauses| trail_client_models::CapturePauses::from_raw(pauses.as_str())),
            ..CaptureExportOptions::default()
        }
    }
}

/// Exports through the daemon and, with `output`, copies the file there.
async fn write_export(
    reference: CaptureReference,
    options: CaptureExportOptions,
    output: Option<&str>,
    force: bool,
    environment: &dyn CommandEnvironment,
    json: bool,
) -> Operation<CaptureExport> {
    let destination =
        output.map(|output| absolute_output_path(output, &environment.current_directory())).transpose()?;
    // Avoid rendering a new gallery file for a known conflict. Publication still enforces
    // exclusive creation if another writer claims the path during rendering.
    if let Some(destination) = &destination
        && !force
        && destination.exists()
    {
        return Err(field_error(
            TrailClientErrorCode::InvalidArgument,
            "The output file already exists. Pass --force to replace it.",
            "outputPath",
            &destination.display().to_string(),
        )
        .into());
    }
    let exporting = environment.export_capture(&reference, options.clone());
    let export = with_progress(environment, json, "Exporting\u{2026}", exporting).await?.export;
    match environment.read_capture(&reference).await {
        Ok(read) => {
            if let Some(note) = read.capture.unframed_note(&options) {
                TrailCommandOutput::new(environment).diagnostic("capture_without_frame", note);
            }
        }
        // The file is written; only whether it has a frame stays unsaid.
        Err(error) => LOG.debug("Exported capture not read", &[("error", LogValue::private(error))]),
    }
    let Some(destination) = destination else {
        return Ok(export);
    };
    copy_export(Path::new(&export.path), &destination, force)?;
    Ok(CaptureExport { path: destination.display().to_string(), ..export })
}

/// Copies the export without holding it in memory, sharing its blocks where the volume can, and
/// publishes it whole: without `force` with one exclusive hard link, so an existing file is never
/// replaced.
fn copy_export(source: &Path, destination: &Path, force: bool) -> Result<(), TrailClientError> {
    if !std::fs::File::open(source).and_then(|file| file.metadata()).is_ok_and(|info| info.is_file()) {
        return Err(field_error(
            TrailClientErrorCode::Internal,
            "The export could not be read to copy it.",
            "path",
            &source.display().to_string(),
        ));
    }
    let staging = destination.with_file_name(format!(".trail-export-{}.tmp", uuid::Uuid::new_v4()));
    let published = std::fs::copy(source, &staging).and_then(|_| {
        if force { trail_host::replace_file(&staging, destination) } else { std::fs::hard_link(&staging, destination) }
    });
    if let Err(error) = std::fs::remove_file(&staging)
        && error.kind() != std::io::ErrorKind::NotFound
    {
        LOG.debug("Could not remove export staging file", &[("error", LogValue::private(error.to_string()))]);
    }
    published.map_err(|error| {
        let path = destination.display().to_string();
        if !force && destination.exists() {
            return field_error(
                TrailClientErrorCode::InvalidArgument,
                "The output file already exists. Pass --force to replace it.",
                "outputPath",
                &path,
            );
        }
        LOG.debug("The export was not copied.", &[("error", LogValue::private(error.to_string()))]);
        TrailClientError::new(TrailClientErrorCode::Internal, "The screenshot could not be written to the output path.")
            .detail("outputPath", path)
            .cause(TrailClientErrorCode::Internal)
    })
}

fn receipt_line(export: &CaptureExport) -> String {
    export.export_id.as_ref().map(|id| format!("\nExport {id}  completed")).unwrap_or_default()
}

fn export_description(export: &CaptureExport) -> String {
    let mut line = format!("{}x{}", export.width, export.height);
    if let Some(codec) = export.codec {
        line += &format!(" {}", codec.as_str());
    }
    if let Some(duration) = export.duration_milliseconds {
        line += &format!("  {:.1} s", duration as f64 / 1000.0);
    }
    line += &format!("  {}", file_byte_count(export.byte_count, "KB"));
    let mut text = format!("{}\n{line}{}", export.path, receipt_line(export));
    if export.captions == Some(true) {
        text += "\nScreen reader captions: drawn and subtitle track";
    }
    text
}

#[derive(Serialize)]
struct CaptureCommandResult<'a> {
    capture: &'a Capture,
    #[serde(skip_serializing_if = "Option::is_none")]
    export: Option<&'a CaptureExport>,
}

#[async_trait]
impl TrailRun for CaptureImageCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.image";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = with_progress(
                environment,
                self.json,
                "Capturing\u{2026}",
                environment.start_capture(&selected, api::CaptureKind::Image, self.app.as_deref(), None),
            )
            .await?;
            let export = match self.output.as_deref() {
                Some(output) => Some(
                    write_export(
                        CaptureReference::Id(result.capture.capture_id.clone()),
                        self.style.options(),
                        Some(output),
                        self.force,
                        environment,
                        self.json,
                    )
                    .await?,
                ),
                None => None,
            };
            let mut human = capture_description(&result.capture);
            if let Some(export) = &export {
                human += &format!("\nExported to {}{}", export.path, receipt_line(export));
            }
            let payload = CaptureCommandResult { capture: &result.capture, export: export.as_ref() };
            printer.success(COMMAND, &payload, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureVideoStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.video.start";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let device_sound = self.device_sound.map(|value| value == CaptureSwitch::On);
            let result = environment
                .start_capture(&selected, api::CaptureKind::Video, self.app.as_deref(), device_sound)
                .await?;
            let capture = &result.capture;
            let device = capture.device_name.as_deref().or(capture.device_id.as_deref()).unwrap_or("the device");
            let human = format!(
                "Recording {id} on {device}\nStop with: trail capture video stop {id}",
                id = capture.capture_id
            );
            let human = with_sound_advice(human, result.sound_advice.as_ref());
            printer.success(COMMAND, &result, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureVideoStopCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.video.stop";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.stop_capture(&self.capture_id).await?;
            let human = with_sound_advice(capture_description(&result.capture), result.sound_advice.as_ref());
            printer.success(COMMAND, &result, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureListCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.list";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let kind = self.kind.map(|kind| match kind {
                CaptureKind::Image => api::CaptureKind::Image,
                CaptureKind::Video => api::CaptureKind::Video,
            });
            let result = environment.list_captures(self.device.as_deref(), kind).await?;
            let mut captures = result.captures;
            for capture in &mut captures {
                capture.exports = None;
            }
            let human = if captures.is_empty() {
                "No Captures.".to_owned()
            } else {
                captures.iter().map(capture_description).collect::<Vec<_>>().join("\n\n")
            };
            let payload = CaptureListResult { page_scans: result.page_scans, captures, metadata: result.metadata };
            printer.success(COMMAND, &payload, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureShowCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.show";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let reference = capture_reference(&self.capture, environment).await?;
            let capture = environment.read_capture(&reference).await?.capture;
            printer.success(COMMAND, &capture, self.json, &capture_description(&capture))
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureImportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.import";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let package = standardized_path(&self.path, &environment.current_directory()).display().to_string();
            let result = environment.import_capture(&package).await?;
            let head = if result.imported { "Imported" } else { "Already in the gallery" };
            let human = format!("{head}\n{}", capture_description(&result.capture));
            printer.success(COMMAND, &result, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureExportCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.export";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let reference = capture_reference(&self.capture, environment).await?;
            let export = write_export(
                reference,
                self.style.options(),
                self.output.as_deref(),
                self.force,
                environment,
                self.json,
            )
            .await?;
            printer.success(COMMAND, &export, self.json, &export_description(&export))
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CaptureDeleteCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "capture.delete";
        let printer = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let result = environment.delete_captures(&self.capture_i_ds).await?;
            let human = if result.deleted.is_empty() {
                "Nothing deleted.".to_owned()
            } else {
                format!("Deleted {}", result.deleted.join(", "))
            };
            printer.success(COMMAND, &result, self.json, &human)
        }
        .await;
        printer.finish(COMMAND, self.json, outcome)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn editing_the_exported_copy_does_not_change_the_gallery_file() {
        let folder = std::env::temp_dir().join(format!("trail-copy-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&folder).unwrap();
        let source = folder.join("source.mp4");
        let destination = folder.join("copy.mp4");
        std::fs::write(&source, "original").unwrap();

        copy_export(&source, &destination, false).unwrap();
        assert_eq!(std::fs::read(&destination).unwrap(), b"original");
        std::fs::write(&destination, "edited").unwrap();
        assert_eq!(std::fs::read(&source).unwrap(), b"original");

        let refused = copy_export(&source, &destination, false).unwrap_err();
        assert_eq!(refused.message, "The output file already exists. Pass --force to replace it.");
        assert_eq!(std::fs::read(&destination).unwrap(), b"edited");
        std::fs::remove_dir_all(folder).unwrap();
    }
}
