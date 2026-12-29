//! The checked headless protocol. Responses can contain app-private data and are
//! never included in logs. This channel is independent of the Mac clipboard.
mod permissions;
pub(super) use permissions::Decisions as PermissionDecisions;
mod regional;
use crate::{Channel, Control};
use async_trait::async_trait;
use trail_android_tools::{AndroidAccessibilitySettingsController, font_scale, text_size, text_sizes};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{Feature, PermissionChange, Simulation, invalid_reply, unavailable, uncertain};
use trail_location::LocationCoordinates;
use trail_tools::{
    AccessibilitySettingKey as Key, AccessibilitySettingState, AccessibilitySettingsCatalog as Catalog,
    AccessibilitySettingsPayload, AccessibilitySettingsReadMode as Mode, AppPermissionsProviderPayload,
    BiometricMatchOutcome, BiometricModality, BiometricPromptProviderPayload, RegionalChanges, RegionalSettings,
};

pub(super) fn features(declarations: &[String]) -> Vec<Feature> {
    use Feature::*;
    let mut result = vec![HitTest, Clipboard, Location, Appearance, TextSize, Biometrics, Regional, Clock];
    if declarations.iter().any(|p| trail_android_tools::AndroidRuntimePermissionParser::kind(p).is_some()) {
        result.extend([Permissions, ResetPermissions]);
    }
    result
}

fn clipboard_command(text: &str) -> TrailResult<String> {
    // The control parser splits words and rejoins them with one space.
    if text.is_empty()
        || text == "(empty)"
        || text.len() + "checked clipboard set ".len() > 4096
        || text.chars().any(char::is_control)
        || text.split_whitespace().collect::<Vec<_>>().join(" ") != text
    {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The Android app clipboard accepts one nonempty line of up to 4074 UTF-8 bytes, with single spaces between words.",
        ));
    }
    Ok(format!("clipboard set {text}"))
}

fn parse_settings(info: &str, mode: Mode) -> TrailResult<AccessibilitySettingsPayload> {
    // Read the app's Configuration, keeping any overrides of a single Activity
    // out of the setting for this instance. Android omits the light qualifier.
    let config = info
        .strip_prefix("app {")
        .and_then(|text| text.split_once("} [isScreenRound="))
        .map(|(value, _)| value)
        .ok_or_else(|| invalid_reply("android_configuration"))?;
    let mut fields = config.split_ascii_whitespace();
    let scale = fields.next().and_then(text_size).ok_or_else(|| invalid_reply("android_font_scale"))?;
    let style = if fields.any(|word| word == "night") { "dark" } else { "light" };
    let mut catalog = AndroidAccessibilitySettingsController::catalog(&text_sizes(Some(&scale)), &[], None);
    catalog.retain(|row| matches!(row.key, Key::Appearance | Key::TextSize));
    let settings = Catalog::expected_keys(mode, &catalog)
        .into_iter()
        .map(|key| {
            let value = if key == Key::Appearance { style.to_owned() } else { scale.clone() };
            AccessibilitySettingState::new(key, Some(value), true, None)
        })
        .collect::<TrailResult<_>>()?;
    AccessibilitySettingsPayload::new(mode, catalog, settings)
}

async fn biometric_state(channel: &mut Channel) -> TrailResult<(bool, bool)> {
    let state = channel.command("biometrics status").await?;
    let (enrolled, showing) =
        state.split_once("; prompt showing: ").map_or((state.as_str(), false), |(e, _)| (e, true));
    match enrolled {
        "enrolled" => Ok((true, showing)),
        "not enrolled" => Ok((false, showing)),
        _ => Err(invalid_reply("android_biometrics")),
    }
}

#[async_trait]
impl Simulation for Control {
    fn camera_sources(&self) -> &'static [trail_tools::CameraSourceKind] {
        use trail_tools::CameraSourceKind::{Image, Pattern};
        &[Image, Pattern]
    }
    async fn camera(
        &self,
        action: trail_instance::camera::Action<'_>,
    ) -> TrailResult<trail_instance::camera::Observation> {
        crate::camera::apply(self, action).await
    }
    async fn camera_picture(&self) -> TrailResult<Option<Vec<u8>>> {
        crate::camera::picture(self).await
    }
    async fn read_clipboard(&self) -> TrailResult<String> {
        self.exchange(async |channel| {
            let text = channel.command("clipboard").await?;
            Ok(if text == "(empty)" { String::new() } else { text })
        })
        .await
    }

    async fn write_clipboard(&self, text: &str) -> TrailResult<()> {
        let command = clipboard_command(text)?;
        self.exchange(async |channel| channel.input(&command).await).await
    }

    async fn location(&self, coordinates: Option<LocationCoordinates>) -> TrailResult<()> {
        let command = coordinates.map_or_else(
            || "location none".to_owned(),
            |point| format!("location {} {}", point.latitude, point.longitude),
        );
        self.exchange(async |channel| {
            channel.input(&command).await?;
            // Disabling delivery leaves Android's last known GPS fix intact.
            // The checked "none" receipt confirms the provider stopped.
            if let Some(target) = coordinates {
                let observed = channel.command("location").await?;
                let (lat, lon) = observed.split_once(", ").ok_or_else(uncertain)?;
                let close =
                    |raw: &str, expected: f64| raw.parse::<f64>().is_ok_and(|v| (v - expected).abs() <= 0.000_001);
                if !close(lat, target.latitude) || !close(lon, target.longitude) {
                    return Err(uncertain());
                }
            }
            Ok(())
        })
        .await
    }

    async fn permissions(&self, change: Option<PermissionChange>) -> TrailResult<AppPermissionsProviderPayload> {
        let mut decisions = self.permission_decisions.lock().await;
        self.exchange(async |channel| {
            permissions::perform(channel, &self.app, &self.declarations, &mut decisions, change).await
        })
        .await
    }

    async fn settings(&self, mode: Mode) -> TrailResult<AccessibilitySettingsPayload> {
        self.exchange(async |channel| parse_settings(&channel.command("config").await?, mode)).await
    }

    async fn change_setting(&self, key: Key, value: &str) -> TrailResult<()> {
        let command = match key {
            Key::Appearance if matches!(value, "dark" | "light") => format!("appearance {value}"),
            Key::TextSize => format!("fontscale {}", font_scale(value).ok_or_else(|| unavailable("text_size"))?),
            _ => return Err(unavailable("set_accessibility_settings")),
        };
        self.exchange(async |channel| {
            channel.command(&command).await?;
            channel.invalidate_screen();
            Ok(())
        })
        .await
    }
    async fn regional(&self) -> TrailResult<RegionalSettings> {
        self.exchange(async |channel| regional::read(channel, &self.initial_zone).await).await
    }
    async fn change_regional(&self, changes: &RegionalChanges, current: &RegionalSettings) -> TrailResult<()> {
        self.exchange(async |channel| regional::set(channel, &self.initial_zone, changes, current).await).await
    }

    fn biometric_sensor(&self) -> Option<BiometricModality> {
        Some(BiometricModality::Fingerprint)
    }
    async fn biometric_prompt(&self) -> TrailResult<BiometricPromptProviderPayload> {
        let (_, active) = self.exchange(async |channel| biometric_state(channel).await).await?;
        Ok(BiometricPromptProviderPayload {
            active,
            modality: if active { BiometricModality::Fingerprint } else { BiometricModality::None },
            anchor: None,
            purpose: Default::default(),
        })
    }

    async fn enrollment(&self, enrolled: Option<bool>) -> TrailResult<bool> {
        self.exchange(async |channel| {
            if let Some(enabled) = enrolled {
                channel.input(if enabled { "biometrics enroll" } else { "biometrics unenroll" }).await?;
            }
            Ok(biometric_state(channel).await?.0)
        })
        .await
    }
    async fn biometric_answer(&self, result: BiometricMatchOutcome) -> TrailResult<()> {
        self.exchange(async |channel| {
            if !biometric_state(channel).await?.1 {
                return Err(unavailable("biometric_prompt"));
            }
            channel
                .input(match result {
                    BiometricMatchOutcome::Match => "biometrics match",
                    BiometricMatchOutcome::NonMatch => "biometrics nomatch",
                })
                .await
        })
        .await
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_configuration_excludes_activity_overrides() {
        for (qualifier, style) in [("night", "dark"), ("", "light")] {
            let raw =
                format!("app {{1.0 [en_US] port {qualifier} 440dpi}} [isScreenRound=false] | activity {{1.3 night}}");
            let response = parse_settings(&raw, Mode::Full).unwrap();
            let appearance = response.settings.iter().find(|row| row.key == Key::Appearance).unwrap();
            assert_eq!(appearance.value.as_deref(), Some(style));
        }
        assert!(parse_settings("invalid", Mode::Full).is_err());
    }

    #[test]
    fn app_permissions_follow_declarations_and_the_clipboard_never_rewrites_text() {
        let empty = features(&[]);
        assert!(empty.contains(&Feature::Biometrics));
        assert!(!empty.contains(&Feature::Permissions));
        assert!(features(&["android.permission.CAMERA".into()]).contains(&Feature::Permissions));
        assert_eq!(clipboard_command("Olá mundo").unwrap(), "clipboard set Olá mundo");
        for text in ["", "(empty)", " a", "a  b", "a\nhome", "a\tb"] {
            assert!(clipboard_command(text).is_err());
        }
    }
}
