use crate::Channel;
use std::{
    sync::OnceLock,
    time::{SystemTime, UNIX_EPOCH},
};
use trail_base::TrailResult;
use trail_instance::{invalid_reply, unavailable, uncertain};
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalSettings, RegionalTimeMode, RegionalTimeZone,
    RegionalValidation,
};

fn zone(value: &str) -> TrailResult<&str> {
    let id = value.split_once(" (android.icu: ").map_or(value, |(zone, _)| zone);
    if id.is_empty() || id.len() > 128 || !id.bytes().all(|c| c.is_ascii_alphanumeric() || b"_+-/:.".contains(&c)) {
        return Err(invalid_reply("android_time_zone"));
    }
    Ok(id)
}

fn clock(value: &str) -> TrailResult<(RegionalClock, SystemTime)> {
    let (time, mode) = value.split_once(' ').ok_or_else(|| invalid_reply("android_clock"))?;
    let instant: SystemTime =
        chrono::DateTime::parse_from_rfc3339(time).map_err(|_| invalid_reply("android_clock_instant"))?.into();
    match mode {
        "(real)" => Ok((RegionalClock::AUTOMATIC, instant)),
        "(set)" => Ok((RegionalClock::new(RegionalTimeMode::Manual, Some(instant))?, SystemTime::now())),
        _ => Err(invalid_reply("android_clock_mode")),
    }
}

pub(super) async fn read(channel: &mut Channel, initial: &OnceLock<String>) -> TrailResult<RegionalSettings> {
    let active = channel.command("timezone").await?;
    let effective = zone(&active)?;
    let inherited = initial.get_or_init(|| effective.to_owned());
    let time_zone = if inherited == effective {
        RegionalTimeZone::Automatic
    } else {
        RegionalTimeZone::Identifier(effective.into())
    };
    let mut languages = Vec::new();
    for raw in channel.command("locale").await?.split(',') {
        let language = RegionalValidation::normalized_language(raw)?;
        if !languages.contains(&language) {
            languages.push(language);
        }
    }
    let region = languages.first().and_then(|tag| RegionalValidation::language_region(tag));
    let (clock, device_time) = clock(&channel.command("clock").await?)?;
    Ok(RegionalSettings {
        languages,
        region,
        time_zone,
        effective_time_zone: effective.into(),
        clock,
        device_time,
        capabilities: RegionalCapabilities::android_instance(),
    })
}

pub(super) async fn set(
    channel: &mut Channel,
    initial: &OnceLock<String>,
    changes: &RegionalChanges,
    current: &RegionalSettings,
) -> TrailResult<()> {
    let zone_target = match &changes.time_zone {
        Some(RegionalTimeZone::Identifier(value)) => Some(RegionalValidation::validated_time_zone(value)?),
        Some(RegionalTimeZone::Automatic) => Some(initial.get().cloned().ok_or_else(|| invalid_reply("launch_zone"))?),
        None => None,
    };
    let locale = changes
        .languages
        .as_ref()
        .map(|list| match list.as_slice() {
            [one] => RegionalValidation::normalized_language(one),
            _ => Err(unavailable("multiple_languages")),
        })
        .transpose()?;
    let target = changes
        .clock
        .map(|value| match value.mode {
            RegionalTimeMode::Automatic => Ok("real".to_owned()),
            RegionalTimeMode::Manual => value
                .custom_time
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|t| t.as_millis().to_string())
                .ok_or_else(|| unavailable("clock_range")),
            _ => Err(unavailable("clock_mode")),
        })
        .transpose()?;
    if let Some(language) = locale {
        if !language.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-') {
            return Err(unavailable("language"));
        }
        channel.command(&format!("locale {language}")).await?;
        channel.invalidate_screen();
        let result = channel.command("locale").await?;
        if result.split(',').next() != Some(language.as_str()) {
            return Err(uncertain());
        }
    }
    if let Some(id) = zone_target
        && current.effective_time_zone != id
    {
        let observed = channel.command(&format!("timezone {id}")).await?;
        if zone(&observed)? != id {
            return Err(uncertain());
        }
    }
    if let Some(time) = target {
        let reply = channel.command(&format!("clock {time}")).await?;
        let (actual, _) = clock(&reply)?;
        if changes.clock.is_none_or(|desired| desired.mode != actual.mode) {
            return Err(uncertain());
        }
    }
    Ok(())
}
