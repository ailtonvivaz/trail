//! The built-in panels of an Android device and the one that is lit, as the guest reports them.

use std::sync::LazyLock;

use regex::Regex;
use trail_base::TrailResult;
use trail_device::DevicePose;
use trail_runtime::{DevicePhysicalOrientation, DevicePosture, ScreenDisplay, ScreenPixelSize};

use crate::text::{lines, trim_horizontal};

/// One built-in panel of an Android device, by its physical identity.
///
/// `physical_id` is the SurfaceFlinger display id (`local:<id>`, what `screencap -d` takes) and
/// `port` its hardware composer port (the low byte of the id). Both are fixed for the life of the
/// device; the LOGICAL display id of a panel that is off changes on every panel swap and is never
/// an identity.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidBuiltInPanel {
    pub physical_id: u64,
    pub port: i64,
    /// The panel's natural (unrotated) pixel buffer.
    pub native_pixel_size: ScreenPixelSize,
}

impl AndroidBuiltInPanel {
    pub fn area(&self) -> i64 {
        self.native_pixel_size.width * self.native_pixel_size.height
    }
}

/// Logical display 0 as the guest drives it: always the lit panel on a foldable.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidDefaultDisplay {
    pub physical_id: u64,
    /// `Surface.ROTATION_*` of the interface, 0...3.
    pub rotation: i64,
    /// The rotated (upright) real size.
    pub real_pixel_size: ScreenPixelSize,
}

static UNIQUE_ID: LazyLock<Regex> = LazyLock::new(|| pattern(r#"uniqueId="local:(\d+)""#));
static PANEL_SIZE: LazyLock<Regex> = LazyLock::new(|| pattern(r#"", (\d+) x (\d+), "#));
static PORT: LazyLock<Regex> = LazyLock::new(|| pattern(r"address \{port=(\d+)"));
static REAL_SIZE: LazyLock<Regex> = LazyLock::new(|| pattern(r"real (\d+) x (\d+)"));
static ROTATION: LazyLock<Regex> = LazyLock::new(|| pattern(r", rotation (\d), "));
static COMMITTED_STATE: LazyLock<Regex> = LazyLock::new(|| pattern(r"identifier=(\d+), name='([A-Z0-9_]+)'"));

fn pattern(source: &str) -> Regex {
    // The patterns are literals of this file; one that does not compile is a bug caught by any test.
    Regex::new(source).expect("a valid literal pattern")
}

/// What `dumpsys display` says about the panels and the lit one.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidDisplaySnapshot {
    /// Every `type INTERNAL` display device (a Pixel Fold lists two; a phone, or a generic foldable
    /// profile that only crops on the host, lists one).
    pub built_in_panels: Vec<AndroidBuiltInPanel>,
    pub default_display: Option<AndroidDefaultDisplay>,
    /// `mDeviceState` of the display manager: the device state whose layout it applied.
    pub display_manager_device_state: Option<i64>,
}

impl AndroidDisplaySnapshot {
    pub fn parse(dumpsys_display: &str) -> Self {
        let mut panels: Vec<AndroidBuiltInPanel> = Vec::new();
        let mut default_physical_id: Option<u64> = None;
        let mut default_info: Option<(i64, ScreenPixelSize)> = None;
        let mut device_state: Option<i64> = None;
        let mut in_default_display = false;
        for raw_line in lines(dumpsys_display) {
            let line = trim_horizontal(raw_line);
            if line.starts_with("DisplayDeviceInfo{")
                && let Some(panel) = Self::built_in_panel(line)
            {
                if !panels.iter().any(|known| known.physical_id == panel.physical_id) {
                    panels.push(panel);
                }
                continue;
            }
            if line.starts_with("Display ") && line.ends_with(':') {
                in_default_display = line == "Display 0:";
                continue;
            }
            if device_state.is_none()
                && let Some(value) = line.strip_prefix("mDeviceState=").and_then(|value| value.parse().ok())
            {
                device_state = Some(value);
                continue;
            }
            if !in_default_display {
                continue;
            }
            if line.starts_with("mPrimaryDisplayDevice=")
                && let Some(marker) = line.rfind("(local:")
            {
                let digits: String = line[marker + "(local:".len()..].chars().take_while(|c| c.is_numeric()).collect();
                default_physical_id = digits.parse().ok();
            } else if line.starts_with("mOverrideDisplayInfo=DisplayInfo{")
                || (default_info.is_none() && line.starts_with("mBaseDisplayInfo=DisplayInfo{"))
            {
                // The window manager's override (rotation applied) wins over the base info.
                if let Some(info) = Self::display_info(line) {
                    default_info = Some(info);
                }
            }
        }
        let default_display = match (default_physical_id, default_info) {
            (Some(physical_id), Some((rotation, real_pixel_size))) => {
                Some(AndroidDefaultDisplay { physical_id, rotation, real_pixel_size })
            }
            _ => None,
        };
        Self { built_in_panels: panels, default_display, display_manager_device_state: device_state }
    }

    fn built_in_panel(line: &str) -> Option<AndroidBuiltInPanel> {
        if !line.contains(", type INTERNAL") {
            return None;
        }
        let id: u64 = first_match(&UNIQUE_ID, line)?.first()?.parse().ok()?;
        let size = first_match(&PANEL_SIZE, line)?;
        let (width, height) = (size.first()?.parse().ok()?, size.get(1)?.parse().ok()?);
        let native = ScreenPixelSize::new(width, height).ok()?;
        let port = first_match(&PORT, line).and_then(|port| port.first()?.parse().ok()).unwrap_or((id & 0xFF) as i64);
        Some(AndroidBuiltInPanel { physical_id: id, port, native_pixel_size: native })
    }

    fn display_info(line: &str) -> Option<(i64, ScreenPixelSize)> {
        let real = first_match(&REAL_SIZE, line)?;
        let size = ScreenPixelSize::new(real.first()?.parse().ok()?, real.get(1)?.parse().ok()?).ok()?;
        let rotation: i64 = first_match(&ROTATION, line)?.first()?.parse().ok()?;
        (0..=3).contains(&rotation).then_some((rotation, size))
    }
}

/// The capture groups of the first match of `pattern` in `text` (groups that did not take part are
/// left out); `None` without a match or without groups.
pub(crate) fn first_match(pattern: &Regex, text: &str) -> Option<Vec<String>> {
    let captures = pattern.captures(text)?;
    if captures.len() <= 1 {
        return None;
    }
    Some(captures.iter().skip(1).flatten().map(|group| group.as_str().to_owned()).collect())
}

/// The guest's committed device state (`cmd device_state state`): `CLOSED`, `HALF_OPENED`,
/// `OPENED`, `REAR_DISPLAY_MODE`, … A state the guest was told to take (`cmd device_state state
/// N`, an app's request) moves the lit panel without moving the Emulator's hinge.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidCommittedDeviceState {
    pub identifier: i64,
    pub name: String,
}

impl AndroidCommittedDeviceState {
    /// `Committed state: DeviceState{identifier=0, name='CLOSED', …}`.
    pub fn parse(output: &str) -> Option<Self> {
        let line = lines(output).find(|line| line.contains("Committed state:"))?;
        let found = first_match(&COMMITTED_STATE, line)?;
        let [identifier, name] = found.as_slice() else { return None };
        Some(Self { identifier: identifier.parse().ok()?, name: name.clone() })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidFoldPanel {
    Cover,
    Inner,
}

impl AndroidFoldPanel {
    pub const ALL: [Self; 2] = [Self::Cover, Self::Inner];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Cover => "cover",
            Self::Inner => "inner",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|panel| panel.as_str() == raw)
    }

    pub fn posture(self) -> DevicePosture {
        match self {
            Self::Cover => DevicePosture::Folded,
            Self::Inner => DevicePosture::Unfolded,
        }
    }

    pub fn from_posture(posture: DevicePosture) -> Self {
        if posture == DevicePosture::Folded { Self::Cover } else { Self::Inner }
    }
}

/// The two panels of a real two-panel Android foldable (Pixel Fold family), read once per Session
/// from the guest. The cover is the smaller panel (a book foldable's outer screen).
///
/// Generic foldable profiles (`7.6in Foldable`, `8in Foldable`, …) have one built-in display and
/// only crop it on the host: they get no layout, so they never get the fold capability.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidFoldPanelLayout {
    pub inner: AndroidBuiltInPanel,
    pub cover: AndroidBuiltInPanel,
}

impl AndroidFoldPanelLayout {
    pub fn new(inner: AndroidBuiltInPanel, cover: AndroidBuiltInPanel) -> Self {
        Self { inner, cover }
    }

    /// `None` unless the guest lists exactly two built-in panels of different sizes.
    pub fn from_snapshot(snapshot: &AndroidDisplaySnapshot) -> Option<Self> {
        let [first, second] = snapshot.built_in_panels.as_slice() else { return None };
        if first.area() == second.area() {
            return None;
        }
        let (cover, inner) = if first.area() < second.area() { (*first, *second) } else { (*second, *first) };
        Some(Self { inner, cover })
    }

    pub fn panel_count(&self) -> i64 {
        2
    }

    pub fn panel(&self, physical_id: u64) -> Option<AndroidFoldPanel> {
        if physical_id == self.inner.physical_id {
            Some(AndroidFoldPanel::Inner)
        } else if physical_id == self.cover.physical_id {
            Some(AndroidFoldPanel::Cover)
        } else {
            None
        }
    }

    pub fn built_in(&self, panel: AndroidFoldPanel) -> AndroidBuiltInPanel {
        match panel {
            AndroidFoldPanel::Cover => self.cover,
            AndroidFoldPanel::Inner => self.inner,
        }
    }

    /// The lit panel's display: its hardware composer port as the identity (stable, small, the
    /// address the guest's own display layout uses), the panel's natural buffer and the clockwise
    /// quarter turns that bring it upright.
    pub fn display(&self, panel: AndroidFoldPanel, rotation: i64) -> TrailResult<ScreenDisplay> {
        let built_in = self.built_in(panel);
        ScreenDisplay::new(
            built_in.port,
            self.panel_count(),
            Some(panel.posture()),
            built_in.native_pixel_size,
            trail_android::single_display::content_rotation(rotation),
        )
    }
}

/// The hinge angles at which an Android foldable lights each panel. The guest switches panels with
/// hysteresis (measured on `pixel_9_pro_fold`, API 36: the cover lights below ~30° closing, the
/// inner panel above ~35° opening); in between, either panel is the right one.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidFoldHingeRanges {
    pub cover_lit_below_degrees: f64,
    pub inner_lit_above_degrees: f64,
}

impl Default for AndroidFoldHingeRanges {
    fn default() -> Self {
        Self { cover_lit_below_degrees: 25.0, inner_lit_above_degrees: 40.0 }
    }
}

impl AndroidFoldHingeRanges {
    /// The panel the guest must light at `degrees`, `None` inside the hysteresis band.
    pub fn expected_panel(&self, degrees: f64) -> Option<AndroidFoldPanel> {
        if degrees < self.cover_lit_below_degrees {
            return Some(AndroidFoldPanel::Cover);
        }
        if degrees > self.inner_lit_above_degrees {
            return Some(AndroidFoldPanel::Inner);
        }
        None
    }

    /// A pose is reachable when the guest lights the pose's panel at the pose's angle. A cover-lit
    /// half-open pose (`tent`, 50°) is not: Android lights the inner panel from ~35° to 180°.
    pub fn reaches(&self, pose: DevicePose) -> bool {
        let preset = pose.preset();
        self.expected_panel(preset.hinge_angle_degrees).is_none_or(|panel| panel.posture() == preset.lit_panel)
    }
}

/// The held orientation the Emulator's physical model rotation stands for.
pub trait AndroidEmulatorOrientation: Sized {
    /// `None` when the device is tilted out of the screen plane (flat, or in between) and the z
    /// turn says nothing. z turns the device in the screen plane, counter-clockwise for positive
    /// degrees: z=90 is the top turned left (`landscapeLeft`), which the guest answers with
    /// `ROTATION_90`.
    fn android_emulator(rotation_x: f64, y: f64, z: f64) -> Option<Self>;

    /// The model z rotation that holds the device this way.
    fn android_emulator_z_degrees(self) -> Option<f64>;
}

impl AndroidEmulatorOrientation for DevicePhysicalOrientation {
    fn android_emulator(x: f64, y: f64, z: f64) -> Option<Self> {
        if !(x.is_finite() && y.is_finite() && z.is_finite())
            || normalized(x).abs() >= 45.0
            || normalized(y).abs() >= 45.0
        {
            return None;
        }
        let z = normalized(z);
        Some(if (-45.0..45.0).contains(&z) {
            Self::Portrait
        } else if (45.0..135.0).contains(&z) {
            Self::LandscapeLeft
        } else if (-135.0..-45.0).contains(&z) {
            Self::LandscapeRight
        } else {
            Self::PortraitUpsideDown
        })
    }

    fn android_emulator_z_degrees(self) -> Option<f64> {
        match self {
            Self::Portrait => Some(0.0),
            Self::LandscapeLeft => Some(90.0),
            Self::PortraitUpsideDown => Some(180.0),
            Self::LandscapeRight => Some(-90.0),
            Self::FaceUp | Self::FaceDown | Self::Unknown => None,
        }
    }
}

/// Degrees in -180..<180.
fn normalized(degrees: f64) -> f64 {
    let mut value = degrees % 360.0;
    if value >= 180.0 {
        value -= 360.0;
    }
    if value < -180.0 {
        value += 360.0;
    }
    value
}
