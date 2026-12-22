//! A chrome's `chrome.json`, and the render strategy it allows.

use serde::Deserialize;
use trail_runtime::HardwareButton;

#[derive(Debug, Default, Deserialize)]
pub(crate) struct DeviceKitChromeManifest {
    #[allow(dead_code, reason = "decoded so a manifest with a malformed identifier is refused")]
    pub identifier: Option<String>,
    pub images: Option<Images>,
    pub paths: Option<Paths>,
    pub inputs: Option<Vec<ManifestButton>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Images {
    pub composite: Option<String>,
    pub top_left: Option<String>,
    pub top: Option<String>,
    pub top_right: Option<String>,
    pub right: Option<String>,
    pub bottom_right: Option<String>,
    pub bottom: Option<String>,
    pub bottom_left: Option<String>,
    pub left: Option<String>,
    pub sizing: Option<Sizing>,
    pub device_padding: Option<DevicePadding>,
}

/// Room the artwork reserves outside the body so a button can poke out of it, in points. Every
/// side is optional in the manifest: iPad only pads the top and the right.
#[derive(Debug, Deserialize)]
pub(crate) struct DevicePadding {
    pub top: Option<f64>,
    pub left: Option<f64>,
    pub bottom: Option<f64>,
    pub right: Option<f64>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Sizing {
    pub left_width: Option<f64>,
    pub right_width: Option<f64>,
    pub top_height: Option<f64>,
    pub bottom_height: Option<f64>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Paths {
    pub simple_outside_border: Option<SimpleOutsideBorder>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct SimpleOutsideBorder {
    pub corner_radius_x: Option<f64>,
    pub corner_radius_y: Option<f64>,
}

#[derive(Debug, Clone, Copy, Deserialize)]
pub(crate) struct Offset {
    pub x: f64,
    pub y: f64,
}

#[derive(Debug, Deserialize)]
pub(crate) struct Offsets {
    pub normal: Option<Offset>,
    /// Where the Simulator slides the button out to under the pointer.
    pub rollover: Option<Offset>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ManifestButton {
    pub name: Option<String>,
    #[serde(rename = "type")]
    pub kind: Option<String>,
    pub usage_page: Option<u64>,
    pub usage: Option<u64>,
    pub image: Option<String>,
    pub image_down: Option<String>,
    pub on_top: Option<bool>,
    pub anchor: Option<String>,
    pub align: Option<String>,
    pub offsets: Option<Offsets>,
}

/// Points the artwork reserves around the body, outside it, for the buttons.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct DeviceKitDevicePadding {
    pub top: f64,
    pub left: f64,
    pub bottom: f64,
    pub right: f64,
}

#[derive(Debug, Clone)]
pub(crate) struct DeviceKitNineSliceAssets {
    pub top_left: String,
    pub top: String,
    pub top_right: String,
    pub right: String,
    pub bottom_right: String,
    pub bottom: String,
    pub bottom_left: String,
    pub left: String,
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct DeviceKitNineSliceSizing {
    pub left_width: f64,
    pub right_width: f64,
    pub top_height: f64,
    pub bottom_height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ButtonAnchor {
    Left,
    Right,
    Top,
    Bottom,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ButtonAlign {
    Leading,
    Center,
    Trailing,
}

#[derive(Debug, Clone)]
pub(crate) struct DeviceKitButton {
    /// The pressable button this artwork is; `None` for one Trail does not press (Home, the
    /// ringer).
    pub button: Option<HardwareButton>,
    pub image: String,
    /// The cap while held down (DeviceKit's `imageDown`, drawn in its place).
    pub image_down: Option<String>,
    pub anchor: ButtonAnchor,
    pub align: ButtonAlign,
    pub x: f64,
    pub y: f64,
    pub rollover_x: Option<f64>,
    pub rollover_y: Option<f64>,
    /// Whether the button is drawn over the body. DeviceKit draws the others under it, so only
    /// the part that sticks out past the body shows.
    pub on_top: bool,
}

/// A chrome drawn from edge and corner pieces around a body, plus the buttons that stick out of it.
#[derive(Debug, Clone)]
pub(crate) struct DeviceKitNineSliceStrategy {
    pub assets: DeviceKitNineSliceAssets,
    pub sizing: DeviceKitNineSliceSizing,
    pub padding: DeviceKitDevicePadding,
    pub buttons: Vec<DeviceKitButton>,
}

#[derive(Debug, Clone)]
pub(crate) enum DeviceKitRenderStrategy {
    /// A fixed artwork. `sizing` (the chrome's bezel insets, in points) scales it up uniformly for
    /// a display larger than the artwork's screen area, as Device Hub does for the iPhone Duo's
    /// inner panel.
    ///
    /// `nine_slice` is the same chrome's edge-and-corner artwork when it ships both. It takes over
    /// when the composite was drawn for another screen aspect than the display it frames (the
    /// iPhone Air shares the 17 Pro Max composite, whose screen opening is taller and wider than
    /// the Air's), because a fixed picture centred on a smaller screen leaves an uneven bezel.
    Composite {
        name: String,
        sizing: Option<DeviceKitNineSliceSizing>,
        padding: DeviceKitDevicePadding,
        nine_slice: Option<DeviceKitNineSliceStrategy>,
    },
    NineSlice(DeviceKitNineSliceStrategy),
}

/// A name that stays inside the folder it is appended to.
pub(crate) fn is_safe_path_component(value: &str) -> bool {
    !value.is_empty() && !value.contains('/') && !value.contains('\\') && value != "." && value != ".."
}

/// DeviceKit's `inputs[].name`. Camera Control has none: no chrome declares it.
pub(crate) fn hardware_button_named(name: &str) -> Option<HardwareButton> {
    match name {
        "volume-up" => Some(HardwareButton::VolumeUp),
        "volume-down" => Some(HardwareButton::VolumeDown),
        "power" => Some(HardwareButton::Power),
        "action" => Some(HardwareButton::Action),
        _ => None,
    }
}

impl DeviceKitChromeManifest {
    pub(crate) fn buttons(&self) -> Vec<DeviceKitButton> {
        self.inputs.iter().flatten().filter_map(DeviceKitButton::from_manifest).collect()
    }

    pub(crate) fn render_strategy(&self) -> Option<DeviceKitRenderStrategy> {
        let images = self.images.as_ref()?;
        let sizing = DeviceKitNineSliceSizing::from_images(images);
        let padding = DeviceKitDevicePadding::from_images(images);
        let nine_slice = match (DeviceKitNineSliceAssets::from_images(images), sizing) {
            (Some(assets), Some(sizing)) => {
                Some(DeviceKitNineSliceStrategy { assets, sizing, padding, buttons: self.buttons() })
            }
            _ => None,
        };
        match &images.composite {
            Some(name) if is_safe_path_component(name) => {
                Some(DeviceKitRenderStrategy::Composite { name: name.clone(), sizing, padding, nine_slice })
            }
            _ => nine_slice.map(DeviceKitRenderStrategy::NineSlice),
        }
    }
}

impl DeviceKitDevicePadding {
    fn from_images(images: &Images) -> Self {
        let Some(padding) = &images.device_padding else { return Self::default() };
        // A negative or non-finite inset would shrink the body past the artwork; read it as none.
        let points = |value: Option<f64>| value.filter(|value| value.is_finite() && *value > 0.0).unwrap_or(0.0);
        Self {
            top: points(padding.top),
            left: points(padding.left),
            bottom: points(padding.bottom),
            right: points(padding.right),
        }
    }
}

impl DeviceKitNineSliceAssets {
    fn from_images(images: &Images) -> Option<Self> {
        let safe = |name: &Option<String>| name.clone().filter(|name| is_safe_path_component(name));
        Some(Self {
            top_left: safe(&images.top_left)?,
            top: safe(&images.top)?,
            top_right: safe(&images.top_right)?,
            right: safe(&images.right)?,
            bottom_right: safe(&images.bottom_right)?,
            bottom: safe(&images.bottom)?,
            bottom_left: safe(&images.bottom_left)?,
            left: safe(&images.left)?,
        })
    }
}

impl DeviceKitNineSliceSizing {
    fn from_images(images: &Images) -> Option<Self> {
        let sizing = images.sizing.as_ref()?;
        let positive = |value: Option<f64>| value.filter(|value| value.is_finite() && *value > 0.0);
        Some(Self {
            left_width: positive(sizing.left_width)?,
            right_width: positive(sizing.right_width)?,
            top_height: positive(sizing.top_height)?,
            bottom_height: positive(sizing.bottom_height)?,
        })
    }
}

impl DeviceKitButton {
    /// The same artwork without a press job: drawn into the shell like Home and the ringer.
    pub(crate) fn drawn_into_shell(mut self) -> Self {
        self.button = None;
        self
    }

    fn from_manifest(manifest: &ManifestButton) -> Option<Self> {
        let image = manifest.image.clone().filter(|image| is_safe_path_component(image))?;
        let anchor = match manifest.anchor.as_deref()?.to_lowercase().as_str() {
            "left" => ButtonAnchor::Left,
            "right" => ButtonAnchor::Right,
            "top" => ButtonAnchor::Top,
            "bottom" => ButtonAnchor::Bottom,
            _ => return None,
        };
        let offset = manifest.offsets.as_ref()?.normal?;
        if !(offset.x.is_finite() && offset.y.is_finite()) {
            return None;
        }
        let align = match manifest.align.as_deref().map(str::to_lowercase).as_deref() {
            Some("leading") => ButtonAlign::Leading,
            None | Some("center") => ButtonAlign::Center,
            Some("trailing") => ButtonAlign::Trailing,
            Some(_) => return None,
        };
        let rollover = manifest
            .offsets
            .as_ref()
            .and_then(|offsets| offsets.rollover)
            .filter(|offset| offset.x.is_finite() && offset.y.is_finite());
        let button = (manifest.kind.as_deref() == Some("button"))
            .then(|| manifest.name.as_deref().and_then(hardware_button_named))
            .flatten();
        Some(Self {
            button,
            image,
            image_down: manifest.image_down.clone().filter(|image| is_safe_path_component(image)),
            anchor,
            align,
            x: offset.x,
            y: offset.y,
            rollover_x: rollover.map(|offset| offset.x),
            rollover_y: rollover.map(|offset| offset.y),
            // Absent means drawn over the body.
            on_top: manifest.on_top.unwrap_or(true),
        })
    }
}
