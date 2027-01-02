use async_trait::async_trait;
use serde::Serialize;
use trail_args::{Arg, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    CameraCodesResult, CameraDescriptionResult, CameraFrameRect, CameraMutationResult, CameraPreviewFormat,
    CameraPreviewOrigin, CameraSource, CameraSourceFit, CameraSourceKind, CameraSourceSelection, ResponseMetadata,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct CameraCommand;

impl CameraCommand {
    pub fn command() -> Command {
        Command::new("camera")
            .about("Inspect and control the Camera source for one device.")
            .subcommand(CameraPreviewCommand::command())
            .subcommand(CameraCodesCommand::command())
            .subcommand(CameraDescribeCommand::command())
            .subcommand(CameraSetCommand::command())
            .subcommand(CameraConfirmCommand::command())
            .subcommand(CameraClearCommand::command())
            .subcommand(CameraHealthCommand::command())
            .subcommand(CameraRestartCommand::command())
            .subcommand(CameraReleaseCommand::command())
            .subcommand(CameraHostCamerasCommand::command())
    }
}

arguments! {
    pub struct CameraPreviewCommand {
        output_path: String = Arg::argument().help("Destination image path."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        max_width: Option<i64> = Arg::option().help("Maximum output width without upscaling."),
        format: String = Arg::option().help("Image format: png or jpeg.").default_value("png"),
        force: bool = Arg::flag().help("Replace an existing destination file."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraPreviewCommand {
    pub fn command() -> Command {
        Command::new("preview").about("Write the current injected Camera frame to a PNG or JPEG file.").parses::<Self>()
    }
}

arguments! {
    pub struct CameraCodesCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraCodesCommand {
    pub fn command() -> Command {
        Command::new("codes").about("Read QR codes from the current injected Camera frame.").parses::<Self>()
    }
}

arguments! {
    pub struct CameraDescribeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraDescribeCommand {
    pub fn command() -> Command {
        Command::new("describe")
            .about("Describe Camera sources, coverage, activation and runtime state.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraSetCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        kind: String = Arg::option().help("Source kind from camera describe (image, video, webcam, pattern, blue or red)."),
        qr: Option<String> = Arg::option().help("Test QR text for blue or red. Use 1 to 256 UTF-8 bytes. Omit to clear the code."),
        path: Option<String> = Arg::option().help("Absolute image or video path."),
        webcam: Option<String> = Arg::option().help("Stable host webcam identifier."),
        app: String = Arg::option().help("Application identifier to receive the camera source."),
        fit: String = Arg::option().help("Composition mode: contain or cover.").default_value("contain"),
        mirror: Option<bool> = Arg::flag().inversion().help("Flip the picture horizontally, like a selfie camera. Default: on for a webcam, off for an image or video."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraSetCommand {
    pub fn command() -> Command {
        Command::new("set").about("Choose a supported camera source for one app.").parses::<Self>()
    }
}

arguments! {
    pub struct CameraConfirmCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraConfirmCommand {
    pub fn command() -> Command {
        Command::new("confirm")
            .about("Confirm pending Camera activation against the current app process.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraClearCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraClearCommand {
    pub fn command() -> Command {
        Command::new("clear")
            .about("Clear Camera source and ownership without disturbing Network hooks.")
            .parses::<Self>()
    }
}

arguments! {
    /// The Mac's cameras a device can use as its camera source (`camera set --kind webcam`).
    pub struct CameraHostCamerasCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraHostCamerasCommand {
    pub fn command() -> Command {
        Command::new("host-cameras")
            .about("List the Mac cameras a device can use as its webcam source.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct CameraHealthCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraHealthCommand {
    pub fn command() -> Command {
        Command::new("health").about("Check Camera producer and hook health.").parses::<Self>()
    }
}

arguments! {
    pub struct CameraRestartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraRestartCommand {
    pub fn command() -> Command {
        Command::new("restart").about("Restart the Camera producer while preserving source and hooks.").parses::<Self>()
    }
}

arguments! {
    pub struct CameraReleaseCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl CameraReleaseCommand {
    pub fn command() -> Command {
        Command::new("release")
            .about("Release Camera producer resources while preserving desired source state.")
            .parses::<Self>()
    }
}

fn camera_argument_error(field: &str, value: &str) -> TrailClientError {
    field_error(TrailClientErrorCode::InvalidArgument, format!("Invalid Camera {field}: {value}."), "field", field)
}

#[derive(Serialize)]
struct CameraPreviewCommandResult<'a> {
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "outputPath")]
    output_path: &'a str,
    #[serde(rename = "byteCount")]
    byte_count: usize,
    format: CameraPreviewFormat,
    width: i64,
    height: i64,
    origin: CameraPreviewOrigin,
    #[serde(rename = "safeArea")]
    safe_area: &'a CameraFrameRect,
    #[serde(rename = "sessionId")]
    session_id: &'a str,
    generation: u64,
    metadata: &'a ResponseMetadata,
}

#[async_trait]
impl TrailRun for CameraPreviewCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.preview";
        let format = CameraPreviewFormat::from_raw(&self.format)
            .ok_or_else(|| refused_before_running(environment, &camera_argument_error("format", &self.format)))?;
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let destination = absolute_output_path(&self.output_path, &environment.current_directory())?;
            let result = environment.capture_camera_preview(&selected, self.max_width, format.into()).await?;
            let Some(frame) = &result.frame else {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::TargetNotFound,
                    "No injected Camera frame is available.",
                )
                .into());
            };
            environment.write_file(&frame.data, &destination, self.force)?;
            let path = destination.display().to_string();
            let payload = CameraPreviewCommandResult {
                device_id: &result.device_id,
                output_path: &path,
                byte_count: frame.data.len(),
                format: frame.format,
                width: frame.width,
                height: frame.height,
                origin: frame.origin,
                safe_area: &frame.safe_area,
                session_id: &result.session_id,
                generation: result.generation,
                metadata: &result.metadata,
            };
            let human = format!(
                "Camera preview written to {path}\nSize: {} \u{d7} {}, {} bytes",
                frame.width,
                frame.height,
                frame.data.len()
            );
            output.success(COMMAND, &payload, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

fn camera_codes_description(result: &CameraCodesResult) -> String {
    let Some(codes) = &result.codes else {
        return format!("No Camera frame is currently available for {}.", result.device_id);
    };
    if codes.is_empty() {
        return format!("No QR codes detected for {}.", result.device_id);
    }
    let mut lines = vec![format!("Camera codes for {}:", result.device_id)];
    lines.extend(
        codes
            .iter()
            .enumerate()
            .map(|(index, code)| format!("{}. {}: {}", index + 1, code.symbology.as_str(), quoted_text(&code.payload))),
    );
    lines.join("\n")
}

fn camera_description(result: &CameraDescriptionResult) -> String {
    let description = &result.description;
    let runtime = &description.runtime;
    let source = runtime
        .active_source
        .as_ref()
        .or(runtime.pending_source.as_ref())
        .map_or("none", |source| source.kind.as_str());
    let surfaces = description
        .surfaces
        .iter()
        .map(|surface| {
            let state = if surface.supported { "supported" } else { "unsupported" };
            format!("{}={state}", surface.id)
        })
        .collect::<Vec<_>>()
        .join(", ");
    let frame = description
        .frame
        .as_ref()
        .map(|frame| {
            let safe_area = frame
                .safe_area
                .as_ref()
                .map(|area| format!(" safe-area={},{},{}x{}", area.x, area.y, area.width, area.height))
                .unwrap_or_default();
            format!(" frame={}x{} {}{safe_area}", frame.width, frame.height, frame.source.as_str())
        })
        .unwrap_or_default();
    let origin = description.preview_origin.map(|origin| format!(" preview={}", origin.as_str())).unwrap_or_default();
    let warnings = if description.warnings.is_empty() {
        String::new()
    } else {
        let codes: Vec<&str> = description.warnings.iter().map(|warning| warning.code.as_str()).collect();
        format!(" Warnings: {}.", codes.join(", "))
    };
    let kinds = |kinds: &[CameraSourceKind]| kinds.iter().map(|kind| kind.as_str()).collect::<Vec<_>>().join(",");
    let required = if description.requires_cold_boot.is_empty() {
        "none".to_owned()
    } else {
        kinds(&description.requires_cold_boot)
    };
    let hint = description.cold_boot_hint.as_ref().map(|hint| format!(" cold-boot-hint={hint}")).unwrap_or_default();
    let capture = runtime.capture_state.map(|capture| format!(" capture={},", capture.as_str())).unwrap_or_default();
    format!(
        "Camera is {} for {};{capture} source={source}, cold-boot={}, requires-cold-boot=[{required}], fit=[{}], mirror=[{}], applies-on={}, surfaces=[{surfaces}].{hint}{origin}{frame}{warnings}",
        runtime.state.as_str(),
        result.device_id,
        description.cold_boot_policy.as_str(),
        kinds(&description.fit_sources),
        kinds(&description.mirror_sources),
        description.applies_on.as_str()
    )
}

fn camera_mutation_description(action: &str, result: &CameraMutationResult) -> String {
    let current = &result.report.current;
    let guidance = current
        .diagnostic
        .as_ref()
        .and_then(|diagnostic| diagnostic.fields.iter().find(|field| field.key == "requiredFlag"))
        .map(|field| format!(" required-flag={}.", field.value))
        .unwrap_or_default();
    format!(
        "{action} for {}; state={}, transaction={}.{guidance}",
        result.device_id,
        current.state.as_str(),
        result.report.disposition.as_str()
    )
}

#[async_trait]
impl TrailRun for CameraCodesCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.codes";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.read_camera_codes(&selected).await?;
            output.success(COMMAND, &result, self.json, &camera_codes_description(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraDescribeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.describe";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.describe_camera(&selected).await?;
            output.success(COMMAND, &result, self.json, &camera_description(&result))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraSetCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.set";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let kind =
                CameraSourceKind::from_raw(&self.kind).ok_or_else(|| camera_argument_error("kind", &self.kind))?;
            let fit = CameraSourceFit::from_raw(&self.fit).ok_or_else(|| camera_argument_error("fit", &self.fit))?;
            let source = CameraSource::new(kind, self.path.clone(), self.webcam.clone(), fit, self.mirror)?;
            let selection = CameraSourceSelection::new(source, self.app.clone())?.with_qr(self.qr.clone())?;
            let result = environment.set_camera_source(&selected, selection).await?;
            let human = camera_mutation_description("Camera source set", &result);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraConfirmCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.confirm";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.confirm_camera_active(&selected).await?;
            let human = if result.confirmed {
                format!("Camera activation confirmed for {}.", result.device_id)
            } else {
                format!("Camera activation remains pending for {}.", result.device_id)
            };
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

/// The Mac's cameras a device can use as its camera source (`camera set --kind webcam`).
#[async_trait]
impl TrailRun for CameraHostCamerasCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.host-cameras";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.host_cameras(&selected).await?;
            let catalog = &result.catalog;
            let mut lines = vec![format!("Camera access: {}", catalog.authorization.as_str())];
            if catalog.devices.is_empty() {
                lines.push("No Mac cameras found.".to_owned());
            }
            for camera in &catalog.devices {
                let mut line = format!("{}\t{}\t{}", camera.id, camera.kind.as_str(), camera.name);
                if !camera.supported {
                    line += " (unsupported)";
                }
                if camera.selected == Some(true) {
                    line += " (selected)";
                }
                if camera.is_default == Some(true) {
                    line += " (default)";
                }
                lines.push(line);
            }
            output.success(COMMAND, &result, self.json, &lines.join("\n"))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraHealthCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.health";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.camera_runtime_health(&selected).await?;
            let runtime = &result.runtime;
            let capture =
                runtime.capture_state.map(|capture| format!(", capture={}", capture.as_str())).unwrap_or_default();
            let reason = runtime
                .diagnostic
                .as_ref()
                .map(|diagnostic| format!(" Reason: {}.", diagnostic.message))
                .unwrap_or_default();
            let health = if result.healthy { "healthy" } else { "unhealthy" };
            let human = format!(
                "Camera runtime is {health} for {} ({}{capture}).{reason}",
                result.device_id,
                runtime.state.as_str()
            );
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraClearCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.clear";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.clear_camera(&selected).await?;
            let human = camera_mutation_description("Camera source cleared", &result);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraRestartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.restart";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.restart_camera_runtime(&selected).await?;
            let human = camera_mutation_description("Camera runtime restarted", &result);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for CameraReleaseCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "camera.release";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.release_camera_runtime(&selected).await?;
            let human = camera_mutation_description("Camera runtime released", &result);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
