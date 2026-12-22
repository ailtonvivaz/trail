//! The default display's geometry read over ADB, for a Session whose Runner cannot start yet (a
//! locked device). It is the same geometry the Runner reports: `Display.getRealMetrics` pixels,
//! already turned with the display, in logical points of `densityDpi / 160`, minus the
//! accelerometer reading the Runner adds as the physical orientation.
//!
//! The primary read is the logical display's `DisplayInfo` in `dumpsys display` (`real W x H` is
//! what `getRealMetrics` returns, `density D` its `densityDpi`), stable since Android 4.2. When
//! that line cannot be parsed, `wm size` and `wm density` give the natural (portrait) geometry,
//! honouring overrides.

use std::path::PathBuf;
use std::sync::LazyLock;
use std::time::Duration;

use regex::Regex;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{ScreenCornerRadii, ScreenGeometry, ScreenPixelSize, ScreenRect};

use crate::command::{AndroidCommand, CommandError, CommandRunner, SharedCommandRunner};
use crate::log::{DISPLAY as LOG, error_field, private};
use crate::single_display;

macro_rules! pattern {
    ($name:ident, $text:literal) => {
        static $name: LazyLock<Regex> =
            LazyLock::new(|| Regex::new($text).expect("a constant expression compiles"));
    };
}

pattern!(REAL_SIZE, r"real (\d+) x (\d+)");
pattern!(DENSITY, r"density (\d+) \(");
pattern!(DISPLAY_ID, r"displayId (\d+)");
pattern!(ROTATION, r", rotation (\d+)");
pattern!(ROUNDED_CORNER, r"RoundedCorner\{position=(\w+), radius=(\d+)");
pattern!(OVERRIDE_SIZE, r"Override size: (\d+)x(\d+)");
pattern!(PHYSICAL_SIZE, r"Physical size: (\d+)x(\d+)");
pattern!(OVERRIDE_DENSITY, r"Override density: (\d+)");
pattern!(PHYSICAL_DENSITY, r"Physical density: (\d+)");

/// The first match's capture groups.
fn first_match<'a>(expression: &Regex, text: &'a str) -> Option<Vec<&'a str>> {
    let captures = expression.captures(text)?;
    Some(captures.iter().skip(1).flatten().map(|group| group.as_str()).collect())
}

fn number(expression: &Regex, text: &str, group: usize) -> Option<i64> {
    first_match(expression, text)?.get(group)?.parse().ok()
}

/// Why the ADB read did not give a geometry.
#[derive(Debug, thiserror::Error)]
pub enum DisplayReadError {
    #[error(transparent)]
    Command(#[from] CommandError),
    #[error(transparent)]
    Trail(#[from] TrailError),
}

#[derive(Clone)]
pub struct AndroidDisplayGeometryReader {
    adb_path: PathBuf,
    serial: String,
    runner: SharedCommandRunner,
    timeout: Duration,
}

impl AndroidDisplayGeometryReader {
    pub fn new(
        adb_path: impl Into<PathBuf>,
        serial: impl Into<String>,
        runner: SharedCommandRunner,
        timeout: Duration,
    ) -> Self {
        Self { adb_path: adb_path.into(), serial: serial.into(), runner, timeout }
    }

    pub async fn read(&self) -> Result<ScreenGeometry, DisplayReadError> {
        let display = self.shell(&["dumpsys", "display"], 4 * 1_024 * 1_024).await?;
        if let Some(geometry) = geometry_from_dumpsys_display(&display)? {
            return Ok(geometry);
        }
        LOG.debug(
            "android_display_geometry_dumpsys_unparsed",
            &[("serial", private(&self.serial)), ("bytes", private(display.len()))],
        );
        let size = self.shell(&["wm", "size"], 16 * 1_024).await?;
        let density = self.shell(&["wm", "density"], 16 * 1_024).await?;
        geometry_from_window_manager(&size, &density)?.ok_or_else(|| {
            unreadable("The Android display geometry could not be read over ADB.", "android-display-geometry").into()
        })
    }

    /// The default display's `Surface.ROTATION_*` (0...3), the interface rotation the guest draws
    /// with. The screen stream needs it: the Emulator's host frame follows only the PHYSICAL
    /// rotation, so an interface turned on a device held still arrives lying on its side.
    pub async fn read_surface_rotation(&self) -> Result<i64, DisplayReadError> {
        let display = self.shell(&["dumpsys", "display"], 4 * 1_024 * 1_024).await?;
        surface_rotation_from_dumpsys_display(&display).ok_or_else(|| {
            unreadable("The Android display rotation could not be read over ADB.", "android-display-rotation").into()
        })
    }

    /// The upright geometry and the interface rotation from one `dumpsys display`, for input that
    /// addresses the native panel (the Emulator's touch injection).
    pub async fn read_with_rotation(&self) -> Result<(ScreenGeometry, i64), DisplayReadError> {
        let display = self.shell(&["dumpsys", "display"], 4 * 1_024 * 1_024).await?;
        let geometry = geometry_from_dumpsys_display(&display)?;
        match (geometry, surface_rotation_from_dumpsys_display(&display)) {
            (Some(geometry), Some(rotation)) => Ok((geometry, rotation)),
            _ => Err(unreadable(
                "The Android display geometry could not be read over ADB.",
                "android-display-geometry-rotation",
            )
            .into()),
        }
    }

    async fn shell(&self, arguments: &[&str], output_limit_bytes: usize) -> Result<String, DisplayReadError> {
        let mut all = vec!["-s", self.serial.as_str(), "shell"];
        all.extend_from_slice(arguments);
        let mut command = AndroidCommand::new(&self.adb_path, all);
        command.output_limit_bytes = output_limit_bytes;
        let result = self.runner.run(command, self.timeout).await?;
        if !result.termination.succeeded() {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The Android display geometry read failed over ADB.",
            )
            .retryable(true)
            .detail("operation", arguments.join(" "))
            .into());
        }
        Ok(result.standard_output)
    }
}

fn unreadable(message: &str, operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, message).retryable(true).detail("operation", operation)
}

/// The `DisplayInfo` line of display 0; the window manager's override (rotation applied) wins over
/// the base info.
fn default_display_line(output: &str) -> Option<&str> {
    let candidates: Vec<&str> = output
        .split(['\n', '\r'])
        .filter(|line| {
            line.contains("DisplayInfo{")
                && first_match(&DISPLAY_ID, line).and_then(|groups| groups.first().copied()) == Some("0")
        })
        .collect();
    candidates
        .iter()
        .find(|line| line.contains("mOverrideDisplayInfo="))
        .or_else(|| candidates.first())
        .copied()
}

/// The default display's geometry from `dumpsys display`, or `None` when no `DisplayInfo` of
/// display 0 states its real size and density.
pub fn geometry_from_dumpsys_display(output: &str) -> TrailResult<Option<ScreenGeometry>> {
    let Some(line) = default_display_line(output) else { return Ok(None) };
    let (Some(width), Some(height), Some(density)) =
        (number(&REAL_SIZE, line, 0), number(&REAL_SIZE, line, 1), number(&DENSITY, line, 0))
    else {
        return Ok(None);
    };
    let Some(geometry) = geometry(width, height, density)? else { return Ok(None) };
    // The corners follow the display's current rotation, like the real size does: they are already
    // in the upright (interface) picture.
    let upright = geometry.with_corner_radii(corner_radii(line))?;
    // The interface's turn, as the Runner reports it (`surfaceRotation`).
    match rotation(line) {
        Some(rotation) => single_display::geometry(&upright, rotation, None).map(Some),
        None => Ok(Some(upright)),
    }
}

/// The official rounded-corner radii of `roundedCorners RoundedCorners{[RoundedCorner{position=
/// TopLeft, radius=95, center=...}, ...]}` (pixels), or `None` when the display states none, a
/// corner is missing or every radius is zero (a square display).
pub fn corner_radii(line: &str) -> Option<ScreenCornerRadii> {
    let (_, tail) = line.split_once("roundedCorners RoundedCorners{")?;
    let mut radii = std::collections::HashMap::new();
    for captures in ROUNDED_CORNER.captures_iter(tail) {
        let (_, [name, radius]) = captures.extract();
        if let Ok(radius) = radius.parse::<f64>() {
            radii.insert(name, radius);
        }
    }
    let radius = |name: &str| radii.get(name).copied();
    ScreenCornerRadii::new(radius("TopLeft")?, radius("TopRight")?, radius("BottomRight")?, radius("BottomLeft")?)
        .inspect_err(|error| LOG.debug("android_display_corner_radii_invalid", &[error_field(error)]))
        .ok()
        .filter(|radii| !radii.is_zero())
}

/// `rotation N` of the same `DisplayInfo` line the geometry comes from.
pub fn surface_rotation_from_dumpsys_display(output: &str) -> Option<i64> {
    rotation(default_display_line(output)?)
}

fn rotation(line: &str) -> Option<i64> {
    number(&ROTATION, line, 0).filter(|rotation| (0..=3).contains(rotation))
}

/// The natural geometry from `wm size` and `wm density`; an override wins over the physical value,
/// as it does for the display.
pub fn geometry_from_window_manager(wm_size: &str, wm_density: &str) -> TrailResult<Option<ScreenGeometry>> {
    let size = first_match(&OVERRIDE_SIZE, wm_size).or_else(|| first_match(&PHYSICAL_SIZE, wm_size));
    let density =
        first_match(&OVERRIDE_DENSITY, wm_density).or_else(|| first_match(&PHYSICAL_DENSITY, wm_density));
    let parsed = |groups: &Option<Vec<&str>>, index: usize| {
        groups.as_ref().and_then(|groups| groups.get(index)?.parse::<i64>().ok())
    };
    match (parsed(&size, 0), parsed(&size, 1), parsed(&density, 0)) {
        (Some(width), Some(height), Some(density)) => geometry(width, height, density),
        _ => Ok(None),
    }
}

/// The Runner's conversion: points are pixels over `densityDpi / 160`.
pub fn geometry(pixel_width: i64, pixel_height: i64, density_dpi: i64) -> TrailResult<Option<ScreenGeometry>> {
    if pixel_width <= 0 || pixel_height <= 0 || density_dpi <= 0 {
        return Ok(None);
    }
    let scale = density_dpi as f64 / 160.0;
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, pixel_width as f64 / scale, pixel_height as f64 / scale)?,
        Some(ScreenPixelSize::new(pixel_width, pixel_height)?),
        scale,
        None,
        None,
        None,
    )
    .map(Some)
}
