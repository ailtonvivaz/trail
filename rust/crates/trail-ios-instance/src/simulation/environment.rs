//! Environment retained across a process replacement of the same instance.
//! Nothing here enters the journal. In particular, clipboard text is only in
//! memory while the original process hands off to its successor.
use super::{Inner, appearance, features};
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::{Axis, Feature, invalid_reply, uncertain};
use trail_location::LocationCoordinates;
use trail_tools::{AccessibilitySettingState, AccessibilitySettingsReadMode};

/// The engine offers no location readback. Remember the last confirmed fix
/// from the common trip player. A fresh app has not received any fix yet.
#[derive(Clone, Copy, Default)]
pub(crate) enum DeviceLocation {
    #[default]
    Untouched,
    Disabled,
    Fix(LocationCoordinates),
}

impl DeviceLocation {
    pub(super) async fn apply(self, inner: &Arc<Inner>) -> TrailResult<()> {
        if matches!(self, Self::Untouched) {
            return Ok(());
        }
        let enabled = matches!(self, Self::Fix(_));
        let previous = inner.read("permissions").await?["locationServicesEnabled"]
            .as_bool()
            .ok_or_else(|| invalid_reply("location_services"))?;
        if previous != enabled {
            inner.mutate("location", json!({"enabled":enabled})).await?;
            if inner.read("permissions").await?["locationServicesEnabled"] != enabled {
                return Err(uncertain());
            }
        }
        if let Self::Fix(point) = self {
            inner.mutate("location", json!({"lat":point.latitude,"lon":point.longitude})).await?;
        }
        Ok(())
    }
}

pub(crate) struct Environment {
    location: DeviceLocation,
    clipboard: Option<String>,
    display: Vec<AccessibilitySettingState>,
    biometric: Option<bool>,
    clock: Option<(Value, u64)>,
    landscape: bool,
}

impl Environment {
    pub(crate) async fn capture(inner: &Inner, location: DeviceLocation) -> TrailResult<Self> {
        let offers = features(&inner.hello);
        let clipboard = if offers.contains(&Feature::Clipboard) {
            Some(
                inner.read("clipboard").await?["text"]
                    .as_str()
                    .filter(|s| s.len() <= 8192)
                    .ok_or_else(|| invalid_reply("clipboard"))?
                    .to_owned(),
            )
        } else {
            None
        };
        let display = if offers
            .iter()
            .any(|f| matches!(f, Feature::Appearance | Feature::Display | Feature::TextSize | Feature::Signals))
        {
            appearance::read(inner, AccessibilitySettingsReadMode::Full).await?.settings
        } else {
            vec![]
        };
        let biometric = if offers.contains(&Feature::Biometrics) {
            Some(
                inner.read("biometrics").await?["enrolled"]
                    .as_bool()
                    .ok_or_else(|| invalid_reply("biometric_enrollment"))?,
            )
        } else {
            None
        };
        let clock = if offers.contains(&Feature::Clock) {
            let time = inner.read("regional_clock").await?;
            (time["mode"] != "real" || time["time_zone"] != "system").then(|| (time, inner.lease.clock.now()))
        } else {
            None
        };
        let landscape = if crate::gestures::features(&inner.hello).contains(&Feature::Rotate) {
            let (screen, _) = crate::surface::geometry(&inner.read("geometry").await?, None)?;
            screen.viewport_in_screen_points.width > screen.viewport_in_screen_points.height
        } else {
            false
        };
        Ok(Self { location, clipboard, display, biometric, clock, landscape })
    }

    pub(crate) async fn restore(self, inner: &Arc<Inner>) -> TrailResult<()> {
        if let Some((time, at)) = self.clock {
            let mut args = json!({"mode":time["mode"],"time_zone":time["time_zone"]});
            if time["mode"] != "real" {
                let before = time["unix_ms"].as_u64().ok_or_else(|| invalid_reply("clock_time"))?;
                let elapsed =
                    if time["mode"] == "running" { inner.lease.clock.now().saturating_sub(at) / 1_000_000 } else { 0 };
                args["unix_ms"] = before.saturating_add(elapsed).min(7_258_118_399_999).into();
            }
            inner.mutate("set_regional_clock", args).await?;
        }
        if let Some(text) = self.clipboard.filter(|text| !text.is_empty()) {
            inner.mutate("set_clipboard", json!({"text":text})).await?;
            if inner.read("clipboard").await?["text"] != text {
                return Err(uncertain());
            }
        }
        self.location.apply(inner).await?;
        if let Some(enrolled) = self.biometric
            && inner.read("biometrics").await?["enrolled"] != enrolled
        {
            inner.mutate("biometric_enrollment", json!({"sensor":"face_id", "enrolled":enrolled})).await?;
        }
        if !self.display.is_empty() {
            let after = appearance::read(inner, AccessibilitySettingsReadMode::Full).await?;
            for previous in self.display {
                if let Some(value) = previous.value
                    && after.settings.iter().any(|s| s.key == previous.key && s.value.as_ref() != Some(&value))
                {
                    appearance::set(inner, previous.key, &value).await?;
                }
            }
        }
        if self.landscape {
            inner.rotate(Axis::Landscape).await?;
        }
        Ok(())
    }
}
