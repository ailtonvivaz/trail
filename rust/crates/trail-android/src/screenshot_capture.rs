//! Captures the Android Emulator host framebuffer and validates it against the geometry already
//! observed from the authenticated Runner. The host composition comes first from the Emulator's
//! gRPC endpoint (it follows a Pixel Fold's lit panel), then from the console bridge to the same
//! EmulatorController capture when no endpoint is reachable. A logical `adb screencap` is retained
//! only for an emulator whose host capture is genuinely unavailable; incoherent host bytes never
//! fall through to a second source.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use trail_base::{
    ContinuousRuntimeClock, OnDrop, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline,
};
use trail_runtime::{
    DevicePhysicalOrientation, PlatformScreenshot, ScreenGeometry, ScreenPixelSize, png_pixel_size,
    screen_output_limits::MAXIMUM_SCREENSHOT_BYTES,
};
use uuid::Uuid;

use crate::log::{SCREENSHOT as LOG, private};
use crate::screenshot_command::{
    AndroidScreenshotCommand, AndroidScreenshotCommandExecuting, AndroidScreenshotCommandExecutionError,
    AndroidScreenshotCommandResult, AndroidSubprocessScreenshotCommandExecutor, MAXIMUM_STANDARD_ERROR_BYTES,
};

/// The Emulator's own host composition of the default display, read as one PNG.
///
/// Like the console bridge (`emu screenrecord screenshot`) it includes `FLAG_SECURE` windows, but it
/// also follows a Pixel Fold's lit panel: folded, the console still composes display 0 at the inner
/// panel's size and stretches the cover into it, while the gRPC frame is the cover itself.
#[async_trait]
pub trait AndroidHostFrameCapturing: Send + Sync {
    /// One PNG of the default display, or `None` when this Emulator has no control endpoint Trail
    /// can reach (not started by Trail) or reports the display inactive. Transport failures are
    /// errors.
    async fn png(&self, serial: &str, timeout: Duration) -> TrailResult<Option<Vec<u8>>>;
}

pub type AndroidScreenshotDebugLog = Arc<dyn Fn(&'static str, &[(&'static str, String)]) + Send + Sync>;

/// How the Emulator's host capture shows a screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AndroidScreenshotHostView {
    Interface,
    /// The interface is turned from the hold: the host would show it sideways or upside down.
    Turned,
    /// The hold is unknown: only a capture on its side can tell.
    HoldUnknown,
}

struct HostUnavailable {
    reason: &'static str,
    termination: Option<String>,
}

enum HostCapture {
    Png(Vec<u8>),
    Unavailable(HostUnavailable),
}

const MULTIPLE_DISPLAYS_NOTICE: &[u8] = b"[Warning] Multiple displays";

pub struct AndroidScreenshotCapturer {
    host_frame_capture: Option<Arc<dyn AndroidHostFrameCapturing>>,
    host_executor: Option<Arc<dyn AndroidScreenshotCommandExecuting>>,
    fallback_executor: Arc<dyn AndroidScreenshotCommandExecuting>,
    clock: SharedClock,
    debug_log: AndroidScreenshotDebugLog,
    /// A physical device has no host composition: the guest's `screencap` is the only source and
    /// it already shows the interface upright, whatever the hold.
    guest_only: bool,
}

impl Default for AndroidScreenshotCapturer {
    fn default() -> Self {
        Self::new()
    }
}

impl AndroidScreenshotCapturer {
    /// Production capturer. Both finite commands share one stateless executor; the gRPC host frame
    /// comes per call from the Session that owns the connection.
    pub fn new() -> Self {
        let executor: Arc<dyn AndroidScreenshotCommandExecuting> =
            Arc::new(AndroidSubprocessScreenshotCommandExecutor);
        Self::with_executors(Some(Arc::clone(&executor)), executor)
    }

    /// Only the logical `screencap` validator, with no host source.
    pub fn with_executor(executor: Arc<dyn AndroidScreenshotCommandExecuting>) -> Self {
        Self::with_executors(None, executor)
    }

    pub fn with_executors(
        host_executor: Option<Arc<dyn AndroidScreenshotCommandExecuting>>,
        fallback_executor: Arc<dyn AndroidScreenshotCommandExecuting>,
    ) -> Self {
        Self {
            host_frame_capture: None,
            host_executor,
            fallback_executor,
            clock: ContinuousRuntimeClock::shared(),
            debug_log: default_debug_log(),
            guest_only: false,
        }
    }

    /// The capture of a physical device: `adb exec-out screencap` only, never a host frame.
    pub fn guest(executor: Arc<dyn AndroidScreenshotCommandExecuting>) -> Self {
        Self { guest_only: true, ..Self::with_executors(None, executor) }
    }

    #[must_use]
    pub fn with_host_frame_capture(mut self, capture: Arc<dyn AndroidHostFrameCapturing>) -> Self {
        self.host_frame_capture = Some(capture);
        self
    }

    #[must_use]
    pub fn with_clock(mut self, clock: SharedClock) -> Self {
        self.clock = clock;
        self
    }

    #[must_use]
    pub fn with_debug_log(mut self, debug_log: AndroidScreenshotDebugLog) -> Self {
        self.debug_log = debug_log;
        self
    }

    /// `host_capture_trusted` false (a foldable whose guest lights a panel its hinge does not
    /// explain) skips the Emulator's own composition, which then draws the panel at the wrong size,
    /// and captures the lit panel in the guest by its physical id.
    ///
    /// `host_frame` is the caller's gRPC host frame (a Session's own connection); `None` uses the
    /// one this capturer was built with.
    pub async fn capture(
        &self,
        adb_path: &Path,
        serial: &str,
        runner_geometry: &ScreenGeometry,
        timeout: Duration,
        host_capture_trusted: bool,
        host_frame: Option<&Arc<dyn AndroidHostFrameCapturing>>,
    ) -> TrailResult<PlatformScreenshot> {
        let host_frame_capture = host_frame.or(self.host_frame_capture.as_ref());
        if adb_path.as_os_str().is_empty() || serial.is_empty() || timeout.is_zero() {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Android screenshot capture requires an ADB path, device serial, and positive deadline.",
            ));
        }
        let Some(expected) = runner_geometry.pixel_size else {
            return Err(read_only_protocol_failure("runner_geometry_missing_pixel_size"));
        };

        let deadline = monotonic_deadline(timeout, self.clock.now());
        let host_view =
            if self.guest_only { AndroidScreenshotHostView::Interface } else { Self::host_view(runner_geometry) };
        // The first source that runs gets the whole budget; later ones what remains of it.
        let first_source_ran = host_view != AndroidScreenshotHostView::Turned
            && host_capture_trusted
            && host_frame_capture.is_some();
        let foldable = runner_geometry.display.is_some_and(|display| display.is_foldable());
        let mut png = if host_view == AndroidScreenshotHostView::Turned {
            // The Emulator draws its host captures as the device is HELD: an interface turned apart
            // from the hold (an app that keeps landscape on a device held in portrait) would arrive
            // on its side. The guest's own capture is the interface upright.
            self.log(
                "android_screenshot_host_skipped",
                &[
                    ("reason", "interface_turned_from_hold".to_owned()),
                    (
                        "contentRotation",
                        runner_geometry
                            .display
                            .map_or_else(|| "none".to_owned(), |display| display.content_rotation.to_string()),
                    ),
                    (
                        "held",
                        runner_geometry
                            .device_physical_orientation
                            .map_or("unknown", |orientation| orientation.as_str())
                            .to_owned(),
                    ),
                ],
            );
            // A foldable's guest capture names the lit panel, the default display.
            self.capture_logical_png(adb_path, serial, timeout, foldable).await?
        } else if !host_capture_trusted {
            self.log("android_screenshot_host_untrusted", &[("reason", "fold_guest_diverged".to_owned())]);
            self.capture_logical_png(adb_path, serial, timeout, true).await?
        } else if let Some(frame) = self.capture_host_frame(host_frame_capture, serial, timeout).await? {
            frame
        } else if let Some(host_executor) = &self.host_executor {
            let remaining = self.remaining(deadline)?;
            match self.capture_host_png(host_executor.as_ref(), adb_path, serial, remaining).await? {
                HostCapture::Png(png) => png,
                HostCapture::Unavailable(unavailable) => {
                    self.log(
                        "android_screenshot_host_unavailable",
                        &[
                            ("reason", unavailable.reason.to_owned()),
                            ("termination", unavailable.termination.unwrap_or_else(|| "none".to_owned())),
                        ],
                    );
                    self.capture_logical_png(adb_path, serial, self.remaining(deadline)?, false).await?
                }
            }
        } else {
            let budget = if first_source_ran { self.remaining(deadline)? } else { timeout };
            self.capture_logical_png(adb_path, serial, budget, false).await?
        };
        if host_view == AndroidScreenshotHostView::HoldUnknown
            && host_capture_trusted
            && is_transposed(&png, expected)?
        {
            // The hold is unknown (a locked Session reads the geometry over ADB): the host's capture
            // on its side is the interface turned from the hold.
            self.log(
                "android_screenshot_host_frame_turned",
                &[("expected", format!("{}x{}", expected.width, expected.height))],
            );
            png = self.capture_logical_png(adb_path, serial, self.remaining(deadline)?, foldable).await?;
        }

        let size =
            png_pixel_size(&png).map_err(|_| read_only_protocol_failure("screenshot_png_header_invalid"))?;
        if size != expected {
            return Err(read_only_protocol_failure("screenshot_pixel_size_mismatch"));
        }
        let geometry = ScreenGeometry::new(
            runner_geometry.viewport_in_screen_points,
            Some(size),
            runner_geometry.scale,
            runner_geometry.device_physical_orientation,
            runner_geometry.display,
            runner_geometry.corner_radii,
        )
        .map_err(|_| read_only_protocol_failure("screenshot_geometry_incoherent"))?;
        let digest: String = Sha256::digest(&png).iter().map(|byte| format!("{byte:02x}")).collect();
        PlatformScreenshot::new(png, geometry, digest)
            .map_err(|_| read_only_protocol_failure("screenshot_platform_contract_rejected"))
    }

    /// The host draws the device as it is held, so it shows the interface only when the hold is the
    /// one the interface's turn stands for (`landscapeLeft` ⇔ `ROTATION_90`), on a single panel and
    /// on either panel of a foldable alike (measured on `pixel_fold`: the inner panel reads 0 held
    /// in portrait and 3 held landscape-left; the cover keeps portrait held sideways). A geometry
    /// without a display (no turn reported) keeps the host: what it captures stays checked against
    /// it. The held orientation is read from the accelerometer on the device's own axes, so a device
    /// whose natural orientation is landscape (a tablet) reads `portrait` held that way, at
    /// `ROTATION_0`.
    pub fn host_view(geometry: &ScreenGeometry) -> AndroidScreenshotHostView {
        let Some(display) = geometry.display else { return AndroidScreenshotHostView::Interface };
        let held_turns = match geometry.device_physical_orientation {
            Some(DevicePhysicalOrientation::Portrait) => 0,
            Some(DevicePhysicalOrientation::LandscapeRight) => 1,
            Some(DevicePhysicalOrientation::PortraitUpsideDown) => 2,
            Some(DevicePhysicalOrientation::LandscapeLeft) => 3,
            Some(
                DevicePhysicalOrientation::FaceUp
                | DevicePhysicalOrientation::FaceDown
                | DevicePhysicalOrientation::Unknown,
            )
            | None => return AndroidScreenshotHostView::HoldUnknown,
        };
        if held_turns == display.content_rotation.rem_euclid(4) {
            AndroidScreenshotHostView::Interface
        } else {
            AndroidScreenshotHostView::Turned
        }
    }

    /// The gRPC host frame, or `None` to continue with the console bridge: no reachable endpoint, an
    /// inactive display, or a transport that failed before answering. A deadline ends the capture;
    /// the bytes are validated by the caller like any host PNG.
    async fn capture_host_frame(
        &self,
        capture: Option<&Arc<dyn AndroidHostFrameCapturing>>,
        serial: &str,
        timeout: Duration,
    ) -> TrailResult<Option<Vec<u8>>> {
        let Some(capture) = capture else { return Ok(None) };
        match capture.png(serial, timeout).await {
            Ok(Some(png)) => Ok(Some(png)),
            Ok(None) => {
                self.log(
                    "android_screenshot_host_frame_unavailable",
                    &[("reason", "no_endpoint_or_frame".to_owned())],
                );
                Ok(None)
            }
            Err(error) if error.code == TrailErrorCode::Timeout => Err(error),
            Err(error) => {
                self.log(
                    "android_screenshot_host_frame_unavailable",
                    &[
                        ("reason", "transport_failed".to_owned()),
                        ("code", error.code.as_str().to_owned()),
                        ("causeType", "TrailError".to_owned()),
                    ],
                );
                Ok(None)
            }
        }
    }

    async fn capture_host_png(
        &self,
        executor: &dyn AndroidScreenshotCommandExecuting,
        adb_path: &Path,
        serial: &str,
        timeout: Duration,
    ) -> TrailResult<HostCapture> {
        let directory = std::env::temp_dir().join(format!("trail-android-screenshot-{}", Uuid::new_v4()));
        if let Err(error) = trail_host::secure_fs::create_private_directory(&directory) {
            LOG.debug("android_screenshot_storage_failed", &[("error", private(error))]);
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Android host screenshot storage could not be prepared.",
            )
            .retryable(true)
            .detail("operation", "android-screenshot-host")
            .cause(TrailErrorCode::Internal));
        }
        let _cleanup = OnDrop::new(|| self.remove_temporary_directory(&directory));

        let command = AndroidScreenshotCommand::new(
            adb_path.to_path_buf(),
            [
                "-s",
                serial,
                "emu",
                "screenrecord",
                "screenshot",
                "--display",
                "0",
                &directory.to_string_lossy(),
            ]
            .map(str::to_owned)
            .to_vec(),
            MAXIMUM_STANDARD_ERROR_BYTES,
            MAXIMUM_STANDARD_ERROR_BYTES,
        );
        let result = match executor.run(command, timeout).await {
            Ok(result) => result,
            Err(error) => {
                use AndroidScreenshotCommandExecutionError as Failure;
                return match error {
                    Failure::SubprocessFailed => Ok(HostCapture::Unavailable(HostUnavailable {
                        reason: "subprocess_unavailable",
                        termination: None,
                    })),
                    Failure::TimedOut | Failure::InvalidOutputLimit => Err(map_command_error(&error, true)),
                    Failure::OutputLimitExceeded => {
                        Err(read_only_protocol_failure("host_command_output_exceeded_limit"))
                    }
                };
            }
        };

        if result.standard_output_truncated || result.standard_error_truncated {
            return Err(read_only_protocol_failure("host_command_diagnostics_truncated"));
        }
        if result.standard_output.len() > MAXIMUM_STANDARD_ERROR_BYTES
            || result.standard_error.len() > MAXIMUM_STANDARD_ERROR_BYTES
        {
            return Err(read_only_protocol_failure("host_command_diagnostics_exceeded_limit"));
        }
        if !result.termination.succeeded() {
            return Ok(HostCapture::Unavailable(HostUnavailable {
                reason: "command_unavailable",
                termination: Some(result.termination.diagnostic_value()),
            }));
        }
        read_host_output(&directory).map(HostCapture::Png)
    }

    async fn capture_logical_png(
        &self,
        adb_path: &Path,
        serial: &str,
        timeout: Duration,
        force_default_display: bool,
    ) -> TrailResult<Vec<u8>> {
        let deadline = monotonic_deadline(timeout, self.clock.now());
        if !force_default_display {
            let png = self
                .run_logical_capture(adb_path, &["-s", serial, "exec-out", "screencap", "-p"], timeout)
                .await?;
            // With more than one display (a Pixel Fold's two panels) `screencap` without `-d`
            // writes this notice to stdout ahead of the PNG. Capture the default display by its
            // physical id.
            if !png.starts_with(MULTIPLE_DISPLAYS_NOTICE) {
                return Ok(png);
            }
        }
        let display_id =
            self.default_display_physical_id_of(adb_path, serial, self.remaining(deadline)?).await?;
        self.log("android_screenshot_logical_multiple_displays", &[("displayID", display_id.clone())]);
        self.run_logical_capture(
            adb_path,
            &["-s", serial, "exec-out", "screencap", "-d", &display_id, "-p"],
            self.remaining(deadline)?,
        )
        .await
    }

    async fn run_logical_capture(
        &self,
        adb_path: &Path,
        arguments: &[&str],
        timeout: Duration,
    ) -> TrailResult<Vec<u8>> {
        let command = AndroidScreenshotCommand::new(
            adb_path.to_path_buf(),
            arguments.to_vec(),
            MAXIMUM_SCREENSHOT_BYTES,
            MAXIMUM_STANDARD_ERROR_BYTES,
        );
        self.run_bounded(command, timeout).await
    }

    /// The physical id (`local:<id>`) of the device that drives logical display 0, which is the lit
    /// panel on a foldable. `screencap -d` takes this id, not the logical one.
    async fn default_display_physical_id_of(
        &self,
        adb_path: &Path,
        serial: &str,
        timeout: Duration,
    ) -> TrailResult<String> {
        let command = AndroidScreenshotCommand::new(
            adb_path.to_path_buf(),
            ["-s", serial, "exec-out", "dumpsys", "display"].map(str::to_owned).to_vec(),
            4 * 1_024 * 1_024,
            MAXIMUM_STANDARD_ERROR_BYTES,
        );
        let output = self.run_bounded(command, timeout).await?;
        Self::default_display_physical_id(&String::from_utf8_lossy(&output))
            .ok_or_else(|| read_only_protocol_failure("default_display_physical_id_unresolved"))
    }

    /// `dumpsys display` lists each logical display as `  Display <n>:` followed by its fields;
    /// `mPrimaryDisplayDevice=<name>(local:<id>)` names the physical device behind it.
    pub fn default_display_physical_id(output: &str) -> Option<String> {
        let mut in_default_display = false;
        for line in output.split(['\n', '\r']).map(str::trim) {
            if line.starts_with("Display ") && line.ends_with(':') {
                in_default_display = line == "Display 0:";
                continue;
            }
            if !in_default_display || !line.starts_with("mPrimaryDisplayDevice=") {
                continue;
            }
            let Some((_, after)) = line.rsplit_once("(local:") else { continue };
            let digits: String = after.chars().take_while(|c| c.is_numeric()).collect();
            return (!digits.is_empty()).then_some(digits);
        }
        None
    }

    async fn run_bounded(
        &self,
        command: AndroidScreenshotCommand,
        timeout: Duration,
    ) -> TrailResult<Vec<u8>> {
        let output_limit = command.standard_output_limit_bytes;
        let error_limit = command.standard_error_limit_bytes;
        let result: AndroidScreenshotCommandResult = self
            .fallback_executor
            .run(command, timeout)
            .await
            .map_err(|error| map_command_error(&error, false))?;
        if result.standard_output_truncated || result.standard_output.len() > output_limit {
            return Err(read_only_protocol_failure("screenshot_stdout_exceeded_limit"));
        }
        if result.standard_error_truncated || result.standard_error.len() > error_limit {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "Android screenshot diagnostics exceeded their bounded capture.",
            )
            .retryable(true)
            .detail("operation", "android-screenshot"));
        }
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "ADB screenshot capture did not exit successfully.",
            )
            .retryable(true)
            .detail("operation", "android-screenshot")
            .detail("termination", result.termination.diagnostic_value()));
        }
        Ok(result.standard_output)
    }

    fn remaining(&self, deadline: u64) -> TrailResult<Duration> {
        match deadline.checked_sub(self.clock.now()) {
            Some(left) if left > 0 => Ok(Duration::from_nanos(left)),
            _ => Err(deadline_exceeded()),
        }
    }

    fn remove_temporary_directory(&self, directory: &PathBuf) {
        if let Err(error) = std::fs::remove_dir_all(directory) {
            self.log(
                "android_screenshot_temporary_cleanup_failed",
                &[("causeType", error.kind().to_string())],
            );
        }
    }

    fn log(&self, event: &'static str, context: &[(&'static str, String)]) {
        (self.debug_log)(event, context);
    }
}

fn default_debug_log() -> AndroidScreenshotDebugLog {
    Arc::new(|event, context| {
        let mut fields: Vec<&(&str, String)> = context.iter().collect();
        fields.sort_by_key(|field| field.0);
        let joined: Vec<String> = fields.iter().map(|(key, value)| format!("{key}={value}")).collect();
        LOG.debug(event, &[("fields", private(joined.join(" ")))]);
    })
}

/// The one PNG the console wrote into its own empty directory.
fn read_host_output(directory: &Path) -> TrailResult<Vec<u8>> {
    let files: Vec<PathBuf> = std::fs::read_dir(directory)
        .and_then(|entries| entries.map(|entry| entry.map(|entry| entry.path())).collect())
        .map_err(|_| read_only_protocol_failure("host_output_directory_unreadable"))?;
    let [file] = files.as_slice() else {
        return Err(read_only_protocol_failure("host_output_file_set_invalid"));
    };
    if !file.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("png")) {
        return Err(read_only_protocol_failure("host_output_file_set_invalid"));
    }
    let metadata = std::fs::symlink_metadata(file)
        .map_err(|_| read_only_protocol_failure("host_output_metadata_unreadable"))?;
    if !metadata.is_file() || metadata.len() == 0 || metadata.len() > MAXIMUM_SCREENSHOT_BYTES as u64 {
        return Err(read_only_protocol_failure("host_output_file_invalid"));
    }
    let png = std::fs::read(file).map_err(|_| read_only_protocol_failure("host_output_file_unreadable"))?;
    if png.len() as u64 != metadata.len() || png.len() > MAXIMUM_SCREENSHOT_BYTES {
        return Err(read_only_protocol_failure("host_output_file_changed"));
    }
    Ok(png)
}

/// Whether `png` is the expected screen a quarter turn off (width and height swapped).
fn is_transposed(png: &[u8], expected: ScreenPixelSize) -> TrailResult<bool> {
    if expected.width == expected.height {
        return Ok(false);
    }
    let size = png_pixel_size(png).map_err(|_| read_only_protocol_failure("screenshot_png_header_invalid"))?;
    Ok(size.width == expected.height && size.height == expected.width)
}

fn read_only_protocol_failure(reason: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::ProtocolMismatch,
        "Android screenshot bytes are incoherent with the active screen geometry.",
    )
    .retryable(true)
    .detail("operation", "android-screenshot")
    .detail("reason", reason)
}

fn deadline_exceeded() -> TrailError {
    TrailError::new(TrailErrorCode::Timeout, "Android screenshot capture exceeded its deadline.")
        .retryable(true)
        .detail("operation", "android-screenshot")
}

fn map_command_error(error: &AndroidScreenshotCommandExecutionError, host: bool) -> TrailError {
    use AndroidScreenshotCommandExecutionError as Failure;
    match error {
        Failure::InvalidOutputLimit => TrailError::new(
            TrailErrorCode::Internal,
            "Android screenshot capture was configured with an invalid output limit.",
        )
        .cause(TrailErrorCode::Internal),
        Failure::TimedOut => deadline_exceeded(),
        Failure::OutputLimitExceeded => read_only_protocol_failure("screenshot_output_exceeded_limit"),
        Failure::SubprocessFailed => TrailError::new(
            TrailErrorCode::HostTransportUnavailable,
            if host {
                "Android host screenshot capture could not be started."
            } else {
                "ADB screenshot capture could not be started."
            },
        )
        .retryable(true)
        .detail("operation", "android-screenshot"),
    }
}
