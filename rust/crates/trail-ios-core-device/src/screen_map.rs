//! The device type's display list (`capabilities.plist` `displays[]`): `displayName` → `screenID`,
//! and the integrated panels' native shape.

use std::collections::{BTreeMap, HashMap};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenPixelSize;

/// XCTest measures a panel one pixel short of its framebuffer on some panels (iPhone Duo's inner
/// panel: 2006×2852 vs 2007×2853); identity is by shape within this tolerance.
const PANEL_SIZE_TOLERANCE: i64 = 2;

/// One integrated panel as the device type declares it.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosIntegratedPanelSpec {
    pub screen_id: i64,
    /// The panel's native (digitizer) buffer, in pixels.
    pub native_pixel_size: ScreenPixelSize,
    pub scale: f64,
    /// Clockwise quarter turns from the panel's native buffer to the device's natural portrait
    /// (`nativeRotation`, degrees counter-clockwise: iPhone Duo's inner panel is 270 → 1).
    pub native_quarter_turns: i64,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct IosCoreDeviceScreenMap {
    pub screen_ids_by_name: HashMap<String, i64>,
    /// Integrated panels by `screenID`.
    pub integrated_panels: BTreeMap<i64, IosIntegratedPanelSpec>,
}

fn number(value: &plist::Value) -> Option<f64> {
    value
        .as_real()
        .or_else(|| value.as_signed_integer().map(|number| number as f64))
        .or_else(|| value.as_boolean().map(|flag| f64::from(u8::from(flag))))
}

fn integer(display: &plist::Dictionary, key: &str) -> Option<i64> {
    display.get(key).and_then(number).map(|number| number as i64)
}

impl IosCoreDeviceScreenMap {
    pub fn new<'a>(
        screen_ids_by_name: impl IntoIterator<Item = (&'a str, i64)>,
        integrated_panels: impl IntoIterator<Item = IosIntegratedPanelSpec>,
    ) -> Self {
        Self {
            screen_ids_by_name: screen_ids_by_name.into_iter().map(|(name, id)| (name.to_owned(), id)).collect(),
            integrated_panels: integrated_panels.into_iter().map(|panel| (panel.screen_id, panel)).collect(),
        }
    }

    /// Reads `SimDeviceType.capabilities` (the parsed `capabilities.plist`).
    pub fn from_capabilities(capabilities: Option<&plist::Value>) -> TrailResult<Self> {
        let displays = capabilities
            .and_then(plist::Value::as_dictionary)
            .and_then(|root| root.get("capabilities")?.as_dictionary())
            .and_then(|inner| inner.get("displays")?.as_array())
            .and_then(|displays| displays.iter().map(plist::Value::as_dictionary).collect::<Option<Vec<_>>>());
        let Some(displays) = displays else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "CoreSimulator does not expose the Simulator display list.",
            ));
        };
        let mut map = Self::default();
        for display in displays {
            let Some(name) = display.get("displayName").and_then(plist::Value::as_string) else { continue };
            let Some(screen_id) = integer(display, "screenID") else { continue };
            if map.screen_ids_by_name.insert(name.to_owned(), screen_id).is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "The Simulator display list names one display twice.",
                )
                .detail("displayName", name));
            }
            if display.get("displayType").and_then(plist::Value::as_string) != Some("integrated") {
                continue;
            }
            match Self::panel(display, screen_id) {
                Some(panel) => map.integrated_panels.insert(screen_id, panel),
                None => map.integrated_panels.remove(&screen_id),
            };
        }
        Ok(map)
    }

    /// The integrated panel whose native buffer matches `size` in either orientation (within the
    /// 2-pixel tolerance). `None` when none or more than one matches.
    pub fn screen_id_matching(&self, size: ScreenPixelSize) -> Option<i64> {
        let close = |a: i64, b: i64| (a - b).abs() <= PANEL_SIZE_TOLERANCE;
        let mut matching = self.integrated_panels.values().filter(|spec| {
            let native = spec.native_pixel_size;
            (close(size.width, native.width) && close(size.height, native.height))
                || (close(size.width, native.height) && close(size.height, native.width))
        });
        match (matching.next(), matching.next()) {
            (Some(only), None) => Some(only.screen_id),
            _ => None,
        }
    }

    /// `None` for a panel whose shape is not fully declared; the lit-panel geometry of such a
    /// panel then fails where it is needed, with its screen ID.
    fn panel(display: &plist::Dictionary, screen_id: i64) -> Option<IosIntegratedPanelSpec> {
        let native_pixel_size = ScreenPixelSize::new(integer(display, "width")?, integer(display, "height")?).ok()?;
        let scale = display.get("scale").and_then(number)?;
        if !(scale.is_finite() && scale > 0.0) {
            return None;
        }
        let degrees = integer(display, "nativeRotation").unwrap_or(0);
        if degrees % 90 != 0 {
            return None;
        }
        Some(IosIntegratedPanelSpec {
            screen_id,
            native_pixel_size,
            scale,
            native_quarter_turns: ((360 - degrees % 360) / 90 + 4) % 4,
        })
    }
}
