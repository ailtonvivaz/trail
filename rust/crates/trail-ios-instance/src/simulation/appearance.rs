use super::{Inner, features};
use serde_json::{Value, json};
use std::sync::Arc;
use trail_base::TrailResult;
use trail_instance::{Feature, invalid_reply, unavailable};
use trail_tools::{
    AccessibilitySettingKey as Key, AccessibilitySettingState, AccessibilitySettingsCatalog as Catalog,
    AccessibilitySettingsPayload, AccessibilitySettingsReadMode as Mode,
};

const SIZES: [&str; 12] = [
    "XS",
    "S",
    "M",
    "L",
    "XL",
    "XXL",
    "XXXL",
    "AccessibilityM",
    "AccessibilityL",
    "AccessibilityXL",
    "AccessibilityXXL",
    "AccessibilityXXXL",
];

fn setting(key: Key) -> Option<(Feature, &'static str, &'static str)> {
    use Feature::{Appearance, Display, Signals, TextSize};
    Some(match key {
        Key::Appearance => (Appearance, "appearance", "style"),
        Key::TextSize => (TextSize, "text_size", "text"),
        Key::BoldText => (Display, "display_setting", "bold_text"),
        Key::IncreaseContrast => (Display, "display_setting", "increase_contrast"),
        Key::ReduceMotion => (Display, "display_setting", "reduce_motion"),
        Key::ReduceTransparency => (Display, "display_setting", "reduce_transparency"),
        Key::InvertColors => (Signals, "accessibility_setting", "invert_colors"),
        Key::ColorFilter => (Signals, "accessibility_setting", "grayscale"),
        Key::ButtonShapes | Key::DisplaySize => return None,
    })
}

fn size_name(raw: &str) -> Option<&'static str> {
    let suffix = raw.strip_prefix("UICTContentSizeCategory").unwrap_or(raw);
    let index = SIZES.iter().position(|&s| s == suffix)?;
    Some(Catalog::IOS_CONTENT_SIZES[index])
}

fn parse(hello: &Value, mode: Mode, look: &Value) -> TrailResult<AccessibilitySettingsPayload> {
    let offers = features(hello);
    let mut catalog = Vec::new();
    let mut settings = Vec::new();
    for mut row in Catalog::ios() {
        let Some((feature, _, name)) = setting(row.key) else { continue };
        if !offers.contains(&feature) {
            continue;
        }
        // Only the in-process grayscale signal is available, not the other system filters.
        if row.key == Key::ColorFilter {
            row.accepted_values = vec!["none".into(), "grayscale".into()];
        }
        row.note = None;
        if mode == Mode::Full || row.key.is_fast_host_setting() {
            let value = match feature {
                Feature::Appearance => look[name].as_str(),
                Feature::TextSize => look[name].as_str().and_then(size_name),
                _ => {
                    let group = if feature == Feature::Signals { "accessibility_settings" } else { "display_settings" };
                    look[group][name]["enabled"].as_bool().map(|enabled| match (row.key, enabled) {
                        (Key::ColorFilter, true) => "grayscale",
                        (Key::ColorFilter, false) => "none",
                        (_, true) => "on",
                        (_, false) => "off",
                    })
                }
            }
            .ok_or_else(|| invalid_reply("display_setting"))?;
            settings.push(AccessibilitySettingState::new(row.key, Some(value.to_owned()), true, None)?);
        }
        catalog.push(row);
    }
    AccessibilitySettingsPayload::new(mode, catalog, settings)
}

pub(super) async fn read(inner: &Inner, mode: Mode) -> TrailResult<AccessibilitySettingsPayload> {
    parse(&inner.hello, mode, &inner.read("look").await?)
}

pub(super) async fn set(inner: &Arc<Inner>, key: Key, value: &str) -> TrailResult<()> {
    let (_, command, name) = setting(key).ok_or_else(|| unavailable("set_accessibility_settings"))?;
    let args = match key {
        Key::Appearance => json!({"value":value}),
        Key::TextSize => {
            let index =
                Catalog::IOS_CONTENT_SIZES.iter().position(|&v| v == value).ok_or_else(|| unavailable("text_size"))?;
            json!({"value":SIZES[index]})
        }
        Key::ColorFilter => json!({"name":name,"value":if value == "grayscale" { "on" } else { "off" }}),
        _ => json!({"name":name,"value":value}),
    };
    inner.mutate(command, args).await
}
