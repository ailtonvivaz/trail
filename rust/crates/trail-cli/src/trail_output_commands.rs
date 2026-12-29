use std::path::Path;

use async_trait::async_trait;
use serde::Serialize;
use trail_api as api;
use trail_args::{Arg, Parsing, arguments};
use trail_client::{
    ScreenCaptureDelivery, ScreenImageFormat, ScreenImageResolution, TrailClientError, TrailClientErrorCode,
    TrailClientResult, VisualAccessibilityLevel, VisualAccessibilityMode, VisualAccessibilitySimulation,
};
use trail_client_models::{
    PerceptionCompactRenderer, ProtectedScreen, ProtectedScreenCredential, ProtectedScreenKind, ResponseMetadata,
    ScreenGeometry, ScreenInfoBrief,
};

use crate::environment::CommandEnvironment;
use crate::*;

pub struct ScreenCommand;

impl ScreenCommand {
    pub fn command() -> Command {
        Command::new("screen")
            .about("Read screen details or save the visible screen or a scrolling page to a file.")
            .subcommand(ScreenInfoCommand::command())
            .subcommand(ScreenImageCommand::command())
            .subcommand(ScreenProtectedCommand::command())
            .default_subcommand("info")
    }
}

arguments! {
    pub struct ScreenInfoCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenInfoCommand {
    pub fn command() -> Command {
        Command::new("info").about("Read the current screen geometry and orientation.").parses::<Self>()
    }
}

arguments! {
    pub struct ScreenProtectedCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenProtectedCommand {
    pub fn command() -> Command {
        Command::new("protected")
            .about(
                "Say whether the screen is one the device keeps out of capture (black in screenshots and the stream).",
            )
            .parses::<Self>()
    }
}

arguments! {
    pub struct ScreenImageCommand {
        output_path: String = Arg::argument().help("Use .png or .jpg/.jpeg. Native resolution and --full-page require .png."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        force: bool = Arg::flag().help("Replace an existing destination file."),
        vision: Option<String> = Arg::option().help("Show the screen as a vision difference sees it: blurred, protan, deutan, tritan, or grayscale."),
        level: Option<i64> = Arg::option().help("With --vision: color severity or blur intensity, 0 through 10."),
        resolution: Option<String> = Arg::option().help("default: longest side 1024 px (JPEG q0.75 for .jpg). native: the captured PNG, full size, .png path only."),
        full_page: bool = Arg::flag().help("Scroll from top to bottom and save one full-size PNG. Scrolling can load content, send analytics or mark items as seen."),
        within: ScrollContainerOptions,
        app: Option<String> = Arg::option().help("App to scroll with --full-page. Defaults to the selected or focused app."),
        max_pages: Option<i64> = Arg::option().help("With --full-page, join up to this many pages, including the first (1 through 50, default 10)."),
        timeout_ms: Option<i64> = Arg::option().help("With --full-page, allow this many milliseconds for capture before restoring the scroll position (1 through 60000, default 30000)."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ScreenImageCommand {
    pub fn command() -> Command {
        Command::new("image")
            .about("Save a screenshot to a file without adding it to the gallery. Use --full-page to include content offscreen.")
            .discussion("With --full-page, Trail scrolls the largest vertical container unless you choose one with --within-id, --within-label, --within-role or --within-value. If a limit is reached, Trail saves the pages joined so far. It tries to return to the starting position. Cancel with Ctrl-C. Vision simulation and resizing are available only for the visible screen.")
            .parses::<Self>()
    }

    async fn save_full_page(&self, environment: &dyn CommandEnvironment, output: &TrailCommandOutput<'_>) -> Operation {
        let destination = absolute_output_path(&self.output_path, &environment.current_directory())?;
        if self.vision.is_some() || self.level.is_some() || self.resolution.as_deref().is_some_and(|r| r != "native") {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "--full-page requires native resolution and cannot be combined with --vision or --level.",
            )
            .into());
        }
        if screen_image_format(&destination)? != ScreenImageFormat::Png {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Use a .png destination with --full-page.",
            )
            .into());
        }
        let request = trail_client_models::ScrollRequest::for_full_page(
            self.app.clone(),
            self.within.query()?,
            self.max_pages,
            self.timeout_ms,
        )?;
        let selected = select_device(self.device.as_deref(), environment)?;
        let image = with_progress(
            environment,
            self.json,
            "Capturing the page…",
            environment.full_page_screenshot(&selected, request),
        )
        .await?;
        environment.write_file(&image.png, &destination, self.force)?;
        let path = destination.display().to_string();
        let result = serde_json::json!({
            "deviceId": selected, "outputPath":path, "pages":image.pages, "stop":image.stop,
            "reachedEnd": image.stop == "end", "positionRestored":image.restored, "byteCount":image.png.len(),
        });
        output.success("screen.image", &result, self.json, &format!("{}\nSaved {path}", image.summary()))
    }
}

arguments! {
    pub struct SnapshotCommand {
        app: Option<String> = Arg::option().help("App identifier. Omit to read the focused surface."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help("Emit the full canonical snapshot as one stable JSON result envelope."),
        include: Vec<String> = Arg::option().parsing(Parsing::UpToNextOption).help("Rarely needed: keyboard (its keys as lines) and offscreen (elements past the screen as lines with their side). Comma or space separated."),
    }
}

impl SnapshotCommand {
    pub fn command() -> Command {
        Command::new("snapshot")
            .about("Read the screen of an app: one line per element; --json gives the full canonical snapshot.")
            .parses::<Self>()
    }
}

/// One terse line for people. `capture_shows`: this device's capture shows protected screens
/// anyway (Android Emulator), so the screen is still reported but the image is not black.
pub(crate) fn protected_screen_description(screen: Option<&ProtectedScreen>, capture_shows: bool) -> String {
    let Some(screen) = screen else {
        return "Not protected: screenshots and the stream show the screen.".to_owned();
    };
    if screen.is_swipe_lock() {
        return "Keyguard up, device NOT locked: swipe up to continue (no credential asked). Not protected: screenshots and the stream show it. Trail never unlocks the device by itself.".to_owned();
    }
    let package = screen.package_name.as_deref();
    let what = match screen.kind {
        ProtectedScreenKind::LockScreen => match screen.credential {
            Some(ProtectedScreenCredential::Pin) => "Lock screen PIN entry".to_owned(),
            Some(ProtectedScreenCredential::Password) => "Lock screen password entry".to_owned(),
            Some(ProtectedScreenCredential::Pattern) => "Lock screen pattern entry".to_owned(),
            Some(ProtectedScreenCredential::Swipe) | None => "Lock screen credential entry".to_owned(),
        },
        ProtectedScreenKind::CredentialConfirmation => match screen.credential {
            Some(ProtectedScreenCredential::Pin) => "Android asking for the device PIN".to_owned(),
            Some(ProtectedScreenCredential::Password) => "Android asking for the device password".to_owned(),
            Some(ProtectedScreenCredential::Pattern) => "Android asking for the device pattern".to_owned(),
            Some(ProtectedScreenCredential::Swipe) | None => "Android asking for the device credential".to_owned(),
        },
        ProtectedScreenKind::BiometricPrompt => {
            package.map_or_else(|| "Fingerprint prompt".to_owned(), |name| format!("Fingerprint prompt for {name}"))
        }
        ProtectedScreenKind::Application => {
            package.map_or_else(|| "Secure app screen".to_owned(), |name| format!("Secure screen of {name}"))
        }
    };
    if capture_shows {
        return format!("Protected: {what}. This device's screenshots and stream show it anyway; input reaches it.");
    }
    let keyboard = if screen.keyboard_shown {
        " The on-screen keyboard is up (hidden too): the first Back only closes it."
    } else {
        ""
    };
    format!("Protected: {what}. Screenshots and the stream show it black; input still reaches it.{keyboard}")
}

/// The geometry an agent needs to read points, without pixels, display, radii and the Session.
pub(crate) fn screen_brief_description(brief: &ScreenInfoBrief) -> String {
    let side = |index: usize| brief.viewport.get(index).copied().map(plain_number).unwrap_or_default();
    format!(
        "Viewport: {} × {} pt\nScale: {}×\nOrientation: {}",
        side(0),
        side(1),
        plain_number(brief.scale),
        raw(&brief.orientation)
    )
}

/// `--include keyboard,offscreen` or `--include keyboard offscreen`.
pub(crate) fn perception_layers(values: &[String]) -> TrailClientResult<Vec<api::PerceptionLayer>> {
    let mut layers = Vec::new();
    for name in values.iter().flat_map(|value| value.split(',')).map(str::trim).filter(|name| !name.is_empty()) {
        let layer = match name {
            "keyboard" => api::PerceptionLayer::Keyboard,
            "offscreen" => api::PerceptionLayer::Offscreen,
            _ => {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    format!("Unknown layer \"{name}\": use keyboard or offscreen."),
                ));
            }
        };
        if !layers.contains(&layer) {
            layers.push(layer);
        }
    }
    Ok(layers)
}

#[async_trait]
impl TrailRun for ScreenInfoCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result =
                with_progress(environment, self.json, "Reading screen…", environment.screen_info(&selected)).await?;
            let brief = ScreenInfoBrief::from(&result);
            output.success("screen", &brief, self.json, &screen_brief_description(&brief))
        }
        .await;
        output.finish("screen", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ScreenProtectedCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result =
                with_progress(environment, self.json, "Reading screen…", environment.protected_screen(&selected))
                    .await?;
            let human =
                protected_screen_description(result.protected_screen.as_ref(), result.capture_shows_protected_screens);
            output.success("screen.protected", &result, self.json, &human)
        }
        .await;
        output.finish("screen.protected", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for SnapshotCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            // --json is the canonical tree, every element: layers shape the agent view only.
            if self.json && !self.include.is_empty() {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "--include shapes the agent view; --json already has every element.",
                )
                .into());
            }
            let layers = perception_layers(&self.include)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = with_progress(environment, self.json, "Reading interface…", async {
                if self.json {
                    environment.capture_perception_snapshot(&selected, self.app.as_deref()).await
                } else {
                    environment.capture_agent_perception_snapshot(&selected, self.app.as_deref(), &layers).await
                }
            })
            .await?;
            output.success("snapshot", &result, self.json, &PerceptionCompactRenderer::text(&result))
        }
        .await;
        output.finish("snapshot", self.json, outcome)
    }
}

/// The file's format follows its extension; the path is never renamed.
pub(crate) fn screen_image_format(path: &Path) -> TrailClientResult<ScreenImageFormat> {
    match path.extension().and_then(|extension| extension.to_str()).map(str::to_lowercase).as_deref() {
        Some("png") => Ok(ScreenImageFormat::Png),
        Some("jpg" | "jpeg") => Ok(ScreenImageFormat::Jpeg),
        _ => Err(TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The destination needs a .png or .jpg extension: it sets the image format.",
        )),
    }
}

fn screen_image_resolution(value: Option<&str>) -> Result<ScreenImageResolution, CommandFailure> {
    match value {
        None => Ok(ScreenImageResolution::Default),
        Some(raw) => ScreenImageResolution::from_raw(raw)
            .ok_or_else(|| CommandFailure::Usage("--resolution must be default or native.".to_owned())),
    }
}

/// `--vision` and `--level` as a simulation; `None` when no vision difference is asked.
type Vision = Option<(VisualAccessibilityMode, VisualAccessibilitySimulation)>;

fn vision_simulation(vision: Option<&str>, level: Option<i64>) -> Result<Vision, CommandFailure> {
    let usage = |message: &str| CommandFailure::Usage(message.to_owned());
    let Some(vision) = vision else {
        return if level.is_none() { Ok(None) } else { Err(usage("--level needs --vision.")) };
    };
    let mode = VisualAccessibilityMode::ALL
        .into_iter()
        .find(|mode| mode.as_str() == vision)
        .ok_or_else(|| usage("--vision must be normal, blurred, protan, deutan, tritan, or grayscale."))?;
    let level = level
        .map(|value| VisualAccessibilityLevel::new(value).ok_or_else(|| usage("--level must be 0 through 10.")))
        .transpose()?;
    Ok(Some((mode, VisualAccessibilitySimulation::with_level(mode, level))))
}

#[derive(Serialize)]
struct ScreenImageCommandResult<'a> {
    #[serde(rename = "deviceId")]
    device_id: &'a str,
    #[serde(rename = "outputPath")]
    output_path: &'a str,
    #[serde(rename = "byteCount")]
    byte_count: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    vision: Option<&'static str>,
    sha256: &'a str,
    geometry: &'a ScreenGeometry,
    #[serde(rename = "sessionId")]
    session_id: &'a str,
    generation: u64,
    #[serde(rename = "capturedAtMonotonicNanoseconds")]
    captured_at_monotonic_nanoseconds: u64,
    metadata: &'a ResponseMetadata,
}

#[async_trait]
impl TrailRun for ScreenImageCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        if self.full_page {
            let outcome = self.save_full_page(environment, &output).await;
            return output.finish("screen.image", self.json, outcome);
        }
        let simulation = vision_simulation(self.vision.as_deref(), self.level)?;
        let resolution = screen_image_resolution(self.resolution.as_deref())?;
        let outcome: Operation = async {
            let destination = absolute_output_path(&self.output_path, &environment.current_directory())?;
            if self.app.is_some()
                || self.max_pages.is_some()
                || self.timeout_ms.is_some()
                || self.within.query()?.is_some()
            {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "--app, --max-pages, --timeout-ms and the --within options require --full-page.",
                )
                .into());
            }
            let format = screen_image_format(&destination)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let capture = with_progress(
                environment,
                self.json,
                "Reading the screen…",
                environment.capture_screen_image(&selected),
            )
            .await?;
            let image = capture.delivered_image(simulation.as_ref().map(|(_, found)| found), resolution, format)?;
            environment.write_file(&image.data, &destination, self.force)?;
            let path = destination.display().to_string();
            let vision = simulation.as_ref().map(|(mode, _)| mode.as_str());
            let result = ScreenImageCommandResult {
                device_id: &capture.device_id,
                output_path: &path,
                byte_count: image.data.len(),
                vision,
                sha256: &capture.sha256,
                geometry: &capture.geometry,
                session_id: &capture.session_id,
                generation: capture.generation,
                captured_at_monotonic_nanoseconds: capture.captured_at_monotonic_nanoseconds,
                metadata: &capture.metadata,
            };
            let vision = vision.map(|mode| format!("Vision: {mode}\n")).unwrap_or_default();
            let human = format!(
                "Screen image written to {path}\n{vision}Size: {} bytes\nSHA-256 of the captured frame: {}",
                image.data.len(),
                capture.sha256
            );
            output.success("screen.image", &result, self.json, &human)
        }
        .await;
        output.finish("screen.image", self.json, outcome)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_human_line_says_when_nothing_is_protected_and_names_the_app_otherwise() {
        let screen = |kind, credential, package: Option<&str>| ProtectedScreen {
            kind,
            credential,
            package_name: package.map(str::to_owned),
            keyboard_shown: false,
        };
        assert!(protected_screen_description(None, false).starts_with("Not protected"));
        let application = screen(ProtectedScreenKind::Application, None, Some("com.example.app"));
        assert!(protected_screen_description(Some(&application), false).contains("Secure screen of com.example.app"));
        let prompt = screen(ProtectedScreenKind::BiometricPrompt, None, Some("com.example.app"));
        assert!(protected_screen_description(Some(&prompt), false).contains("Fingerprint prompt for com.example.app"));
        let lock = screen(ProtectedScreenKind::LockScreen, Some(ProtectedScreenCredential::Pin), None);
        let shown = protected_screen_description(Some(&lock), true);
        assert!(shown.contains("Lock screen PIN entry"), "{shown}");
        assert!(shown.contains("show it anyway"), "{shown}");
        assert!(!shown.contains("black"), "{shown}");
    }

    #[test]
    fn vision_and_level_parse_into_one_simulation_and_a_lone_level_is_refused() {
        assert!(matches!(vision_simulation(None, None), Ok(None)));
        let blurred = VisualAccessibilitySimulation::with_level(
            VisualAccessibilityMode::Blurred,
            VisualAccessibilityLevel::new(2),
        );
        assert!(matches!(
            vision_simulation(Some("blurred"), Some(2)),
            Ok(Some((VisualAccessibilityMode::Blurred, simulation))) if simulation == blurred
        ));
        assert!(vision_simulation(None, Some(3)).is_err());
        assert!(vision_simulation(Some("sepia"), None).is_err());
        assert!(vision_simulation(Some("protan"), Some(11)).is_err());
    }
}
