//! Wall time is process-local. A custom Trail clock keeps advancing from its
//! selected instant, independently of the host's monotonic time and time zone.
use crate::Inner;
use serde_json::{Value, json};
use std::{
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use trail_base::TrailResult;
use trail_instance::{invalid_reply, unavailable, uncertain};
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalSettings, RegionalTimeMode, RegionalTimeZone,
    RegionalValidation,
};

fn text<'a>(source: &'a Value, key: &str) -> TrailResult<&'a str> {
    source[key]
        .as_str()
        .filter(|text| !text.is_empty() && text.len() <= 160 && !text.chars().any(char::is_control))
        .ok_or_else(|| invalid_reply("regional_clock"))
}

fn parse(look: &Value, time: &Value) -> TrailResult<RegionalSettings> {
    let locale = text(look, "locale")?.split('@').next().ok_or_else(|| invalid_reply("locale"))?;
    let language = RegionalValidation::normalized_language(locale)?;
    let zone = text(time, "time_zone")?;
    let time_zone =
        if zone == "system" { RegionalTimeZone::Automatic } else { RegionalTimeZone::Identifier(zone.into()) };
    let clock = match text(time, "mode")? {
        "real" => RegionalClock::AUTOMATIC,
        "fixed" | "running" => {
            let value = time["unix_ms"]
                .as_u64()
                .filter(|&ms| ms <= 7_258_118_399_999)
                .ok_or_else(|| invalid_reply("clock_time"))?;
            RegionalClock::new(RegionalTimeMode::Application, Some(UNIX_EPOCH + Duration::from_millis(value)))?
        }
        _ => return Err(invalid_reply("clock_mode")),
    };
    Ok(RegionalSettings {
        languages: vec![language],
        region: RegionalValidation::region_from_apple_locale(locale),
        time_zone,
        effective_time_zone: text(look, "zone")?.to_owned(),
        clock,
        device_time: SystemTime::now(),
        capabilities: RegionalCapabilities::ios_instance(),
    })
}

pub(super) async fn read(inner: &Inner) -> TrailResult<RegionalSettings> {
    let look = inner.read("look").await?;
    let clock = inner.hello["simulated_clock"] == true && inner.supports("regional_clock");
    let time = if clock { inner.read("regional_clock").await? } else { json!({"mode":"real","time_zone":"system"}) };
    let mut settings = parse(&look, &time)?;
    if let Some(tag @ ("pt-BR" | "en-US")) = inner.hello["language"].as_str() {
        settings.languages = vec![tag.to_owned()];
        settings.region = RegionalValidation::language_region(tag);
    }
    if !clock {
        settings.capabilities.read_only_fields.push(trail_tools::RegionalField::TimeZone);
        settings.capabilities.time_modes = vec![RegionalTimeMode::Automatic];
    }
    Ok(settings)
}

pub(super) async fn set(inner: &Arc<Inner>, changes: &RegionalChanges) -> TrailResult<()> {
    let mut args = json!({});
    if let Some(zone) = &changes.time_zone {
        args["time_zone"] = match zone {
            RegionalTimeZone::Automatic => "system".into(),
            RegionalTimeZone::Identifier(value) => value.clone().into(),
        };
    }
    if let Some(clock) = changes.clock {
        match clock.mode {
            RegionalTimeMode::Automatic => args["mode"] = "real".into(),
            RegionalTimeMode::Application => {
                let time = clock
                    .custom_time
                    .and_then(|v| v.duration_since(UNIX_EPOCH).ok())
                    .filter(|t| t.as_millis() <= 7_258_118_399_999)
                    .ok_or_else(|| unavailable("clock_range"))?;
                args["mode"] = "running".into();
                args["unix_ms"] = (time.as_millis() as u64).into();
            }
            _ => return Err(unavailable("clock_mode")),
        }
    }
    inner.mutate("set_regional_clock", args.clone()).await?;
    let result = inner.read("regional_clock").await?;
    for key in ["time_zone", "mode"] {
        if args.get(key).is_some() && args[key] != result[key] {
            return Err(uncertain());
        }
    }
    Ok(())
}
