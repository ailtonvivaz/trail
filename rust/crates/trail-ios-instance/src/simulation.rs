//! Control v2, always scoped to the driver grant of the admitted generation.
mod appearance;
mod camera;
mod environment;
mod microphone;
pub(super) use camera::Choice as CameraChoice;
pub(super) use environment::{DeviceLocation, Environment};
mod permissions;
mod regional;

use crate::{Control, Inner};
use async_trait::async_trait;
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{Feature, PermissionChange, Simulation, invalid_reply, unavailable, uncertain};
use trail_location::LocationCoordinates;
use trail_tools::{
    AccessibilitySettingKey, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
    AppPermissionsProviderPayload, BiometricMatchOutcome, BiometricModality, BiometricPromptProviderPayload,
    RegionalChanges, RegionalSettings,
};

pub(super) fn features(hello: &Value) -> Vec<Feature> {
    if hello["can_drive"] != true || hello["offline"] != true {
        return Vec::new();
    }
    let has =
        |name: &str| hello["commands"].as_array().is_some_and(|list| list.iter().filter(|v| *v == name).count() == 1);
    let fidelity = &hello["fidelity"];
    let mut result = Vec::new();
    if hello["synthetic_microphone"] == true && fidelity["microphone"] == "simulated" && has("microphone") {
        result.push(Feature::Microphone);
        if hello["supports_microphone_wav"] == true && has("microphone_source") {
            result.push(Feature::MicrophoneSource);
        }
    }
    if hello["synthetic_camera"] == true && has("camera") && has("camera_source") {
        result.extend([Feature::Camera, Feature::CameraQr]);
        if camera::takes_images(hello) {
            result.extend([Feature::CameraClear, Feature::CameraPreview]);
        }
    }
    if hello["diagnostics"] == true && fidelity["diagnostics"] == "process_sample" && has("diagnostics") {
        result.push(Feature::Performance);
        if has("diagnostic_logs") {
            result.push(Feature::Logs);
        }
    }
    if hello["capture_network"] == true
        && hello["loopback_port"].as_u64().is_some_and(|port| (1..=65535).contains(&port))
        && fidelity["network_flows"] == "partial"
        && has("network_flows")
        && has("network_flow")
    {
        result.push(Feature::Network);
    }
    if has("hit_test") && fidelity["hit_test"] == "partial" {
        result.push(Feature::HitTest);
    }
    if has("clipboard") && has("set_clipboard") && fidelity["clipboard"] == "instance" {
        result.push(Feature::Clipboard);
    }
    if has("permissions") && has("permission") && fidelity["permissions"] == "simulated" {
        result.extend([Feature::Permissions, Feature::ResetPermissions]);
    }
    if has("location")
        && has("permissions")
        && fidelity["location"] == "simulated"
        && hello["supports_location_services"] == true
    {
        result.push(Feature::Location);
    }
    for (cmd, feature) in [
        ("appearance", Feature::Appearance),
        ("text_size", Feature::TextSize),
        ("display_setting", Feature::Display),
        ("accessibility_setting", Feature::Signals),
    ] {
        if has("look") && has(cmd) && fidelity[cmd] == "simulated" {
            result.push(feature);
        }
    }
    if has("look") && hello.get("language").is_some() {
        result.push(Feature::Regional);
    }
    if has("look")
        && hello["simulated_clock"] == true
        && fidelity["regional_clock"] == "foundation"
        && has("regional_clock")
        && has("set_regional_clock")
    {
        result.push(Feature::Clock);
    }
    if hello["synthetic_biometrics"] == true
        && fidelity["biometrics"] == "simulated"
        && has("biometrics")
        && has("biometric_enrollment")
        && has("biometric_response")
    {
        result.push(Feature::Biometrics);
    }
    result
}

/// Gives a relaunched app the camera and microphone chosen for it: the engine starts over.
pub(super) async fn restore_media(run: &crate::Active, inner: &Arc<Inner>) -> TrailResult<()> {
    camera::restore(inner, &*run.camera.lock().await).await?;
    let input = run.microphone.lock().await;
    if *input != trail_instance::microphone::Input::TestSignal {
        microphone::play(inner, &input).await?;
    }
    Ok(())
}

impl Inner {
    async fn read(&self, name: &'static str) -> TrailResult<Value> {
        if !self.supports(name) {
            return Err(unavailable("instance_command"));
        }
        self.exchange(name, "", json!({})).await.map(|reply| reply.value)
    }
}

#[async_trait]
impl Simulation for Control {
    async fn microphone(&self) -> TrailResult<trail_instance::microphone::Activity> {
        let inner = self.run.current.read().await;
        microphone::activity(&inner.read("microphone").await?)
    }

    async fn play_microphone(&self, input: trail_instance::microphone::Input) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        let mut chosen = self.run.microphone.lock().await;
        microphone::play(&inner, &input).await?;
        *chosen = input;
        Ok(())
    }

    fn camera_sources(&self) -> &'static [trail_tools::CameraSourceKind] {
        use trail_tools::CameraSourceKind::{Blue, Image, Red};
        if camera::takes_images(&self.run.capabilities) { &[Image, Blue, Red] } else { &[Blue, Red] }
    }

    fn camera_shaped_sources(&self) -> &'static [trail_tools::CameraSourceKind] {
        if camera::takes_images(&self.run.capabilities) { &[trail_tools::CameraSourceKind::Image] } else { &[] }
    }

    async fn camera(
        &self,
        action: trail_instance::camera::Action<'_>,
    ) -> TrailResult<trail_instance::camera::Observation> {
        let inner = self.run.current.read().await;
        camera::apply(&inner, &mut *self.run.camera.lock().await, action).await
    }

    async fn camera_picture(&self) -> TrailResult<Option<Vec<u8>>> {
        let inner = self.run.current.read().await;
        camera::picture(&inner, &*self.run.camera.lock().await).await
    }

    async fn read_clipboard(&self) -> TrailResult<String> {
        let inner = self.run.current.read().await;
        inner.read("clipboard").await?["text"]
            .as_str()
            .filter(|s| s.len() <= 8192)
            .map(str::to_owned)
            .ok_or_else(|| invalid_reply("clipboard"))
    }
    async fn write_clipboard(&self, text: &str) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        if text.len() > 8192 || text.contains('\0') {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The app clipboard accepts up to 8192 bytes of UTF-8 text without null characters.",
            ));
        }
        inner.mutate("set_clipboard", json!({"text":text})).await
    }
    async fn location(&self, coordinates: Option<LocationCoordinates>) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        let location = coordinates.map_or(DeviceLocation::Disabled, DeviceLocation::Fix);
        location.apply(&inner).await?;
        *self.run.location.lock().await = location;
        Ok(())
    }
    async fn permissions(&self, change: Option<PermissionChange>) -> TrailResult<AppPermissionsProviderPayload> {
        let inner = self.run.current.read().await;
        permissions::perform(&inner, change).await
    }
    async fn settings(&self, mode: AccessibilitySettingsReadMode) -> TrailResult<AccessibilitySettingsPayload> {
        let inner = self.run.current.read().await;
        appearance::read(&inner, mode).await
    }
    async fn change_setting(&self, key: AccessibilitySettingKey, value: &str) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        appearance::set(&inner, key, value).await
    }
    async fn regional(&self) -> TrailResult<RegionalSettings> {
        let inner = self.run.current.read().await;
        regional::read(&inner).await
    }
    async fn change_regional(&self, changes: &RegionalChanges, _: &RegionalSettings) -> TrailResult<()> {
        if let Some(languages) = &changes.languages {
            let selection = languages
                .first()
                .filter(|s| matches!(s.as_str(), "pt-BR" | "en-US"))
                .ok_or_else(|| unavailable("instance_language"))?;
            self.run.reopen(Some(selection.clone())).await?;
        }
        let inner = self.run.current.read().await;
        if changes.clock.is_some() || changes.time_zone.is_some() {
            regional::set(&inner, changes).await?;
        }
        Ok(())
    }

    fn biometric_sensor(&self) -> Option<BiometricModality> {
        Some(BiometricModality::Face)
    }
    async fn biometric_prompt(&self) -> TrailResult<BiometricPromptProviderPayload> {
        let inner = self.run.current.read().await;
        let state = inner.read("biometrics").await?;
        let modality = match state["sensor"].as_str() {
            Some("face_id") => BiometricModality::Face,
            Some("touch_id") => BiometricModality::Fingerprint,
            Some("none") => BiometricModality::None,
            _ => return Err(invalid_reply("biometric_sensor")),
        };
        let active = prompt_id(&state)? > 0;
        if active && modality == BiometricModality::None {
            return Err(invalid_reply("biometric_sensor"));
        }
        Ok(BiometricPromptProviderPayload {
            active,
            modality: if active { modality } else { BiometricModality::None },
            anchor: None,
            purpose: Default::default(),
        })
    }
    async fn enrollment(&self, enrolled: Option<bool>) -> TrailResult<bool> {
        let inner = self.run.current.read().await;
        if let Some(enabled) = enrolled {
            inner.mutate("biometric_enrollment", json!({"sensor":"face_id","enrolled":enabled})).await?;
        }
        inner.read("biometrics").await?["enrolled"].as_bool().ok_or_else(|| invalid_reply("biometric_enrollment"))
    }
    async fn biometric_answer(&self, result: BiometricMatchOutcome) -> TrailResult<()> {
        let inner = self.run.current.read().await;
        let id = prompt_id(&inner.read("biometrics").await?)?;
        if id == 0 {
            return Err(unavailable("biometric_prompt"));
        }
        let outcome = match result {
            BiometricMatchOutcome::Match => "match",
            BiometricMatchOutcome::NonMatch => "non-match",
        };
        inner.mutate("biometric_response", json!({"prompt":id,"outcome":outcome})).await?;
        if prompt_id(&inner.read("biometrics").await?)? == id {
            return Err(uncertain());
        }
        Ok(())
    }
}

fn prompt_id(state: &Value) -> TrailResult<u64> {
    state["prompt"].as_u64().filter(|&id| id <= 9_007_199_254_740_991).ok_or_else(|| invalid_reply("biometric_prompt"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_launch_request_alone_grants_no_tools() {
        let mut hint = json!({
            "offline":true, "can_drive":true, "simulated_clock":true,
            "commands":["look", "regional_clock", "set_regional_clock", "clipboard", "set_clipboard"],
            "fidelity":{"regional_clock":"foundation","clipboard":"instance"}
        });
        assert_eq!(features(&hint), [Feature::Clipboard, Feature::Clock]);
        hint["can_drive"] = false.into();
        assert!(features(&hint).is_empty());
        hint["can_drive"] = true.into();
        hint["simulated_clock"] = false.into();
        assert_eq!(features(&hint), [Feature::Clipboard]);
        hint["fidelity"]["clipboard"] = "unknown".into();
        assert!(features(&hint).is_empty());
        hint["simulated_clock"] = true.into();
        hint["commands"] = json!(["look", "regional_clock"]);
        assert!(features(&hint).is_empty());
    }
}
