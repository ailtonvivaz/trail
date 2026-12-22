//! Regional settings: languages, region, time zone and clock.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_tools::{
    RegionalChanges, RegionalClock, RegionalEffect, RegionalField, RegionalMutationResult,
    RegionalPlatform, RegionalPreviewResult, RegionalSettings, RegionalSettingsResult,
    RegionalTimeMode, RegionalTimeZone,
};

use crate::core::{exact_int, metadata, wire_date};

same_names!(fn field_wire(RegionalField) -> api::RegionalField {
    Languages, Region, TimeZone, ApplicationTime,
});
same_names!(fn time_mode(api::RegionalTimeMode) -> RegionalTimeMode {
    Automatic, StatusBar, Application, Manual,
});
same_names!(fn time_mode_wire(RegionalTimeMode) -> api::RegionalTimeMode {
    Automatic, StatusBar, Application, Manual,
});

pub fn regional_settings_response(
    source: &RegionalSettingsResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::RegionalSettingsResponse> {
    Ok(api::RegionalSettingsResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        settings: regional_settings(&source.settings),
        metadata: metadata(correlation_id, version),
    })
}

pub fn regional_change_response(
    source: &RegionalMutationResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::RegionalChangeResponse> {
    Ok(api::RegionalChangeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        settings: regional_settings(&source.settings),
        pending: regional_changes_wire(&source.pending),
        effect: regional_effect(&source.effect),
        receipt: Some(api::RegionalApplyReceipt {
            restarted_home_screen: source.receipt.restarted_home_screen,
            relaunched_application_id: source.receipt.relaunched_application_id.clone(),
        }),
        metadata: metadata(correlation_id, version),
    })
}

pub fn regional_preview_response(
    source: &RegionalPreviewResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::RegionalChangeResponse> {
    Ok(api::RegionalChangeResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        settings: regional_settings(&source.settings),
        pending: regional_changes_wire(&source.pending),
        effect: regional_effect(&source.effect),
        receipt: None,
        metadata: metadata(correlation_id, version),
    })
}

/// The wire change set as the core's, validated there: an invalid clock or zone is refused with
/// `invalid_argument` before the device is touched.
pub fn regional_changes(source: &api::RegionalChanges) -> TrailResult<RegionalChanges> {
    Ok(RegionalChanges {
        languages: source.languages.clone(),
        region: source.region.clone(),
        time_zone: source.time_zone.as_ref().map(time_zone).transpose()?,
        clock: source.clock.as_ref().map(clock).transpose()?,
    })
}

pub fn regional_settings(source: &RegionalSettings) -> api::RegionalSettings {
    let capabilities = &source.capabilities;
    let fields = |fields: &[RegionalField]| fields.iter().copied().map(field_wire).collect();
    api::RegionalSettings {
        languages: source.languages.clone(),
        region: source.region.clone(),
        time_zone: time_zone_wire(&source.time_zone),
        effective_time_zone: source.effective_time_zone.clone(),
        clock: clock_wire(&source.clock),
        device_time: wire_date(source.device_time.into()),
        capabilities: api::RegionalCapabilities {
            platform: platform_wire(capabilities.platform),
            region_is_independent: capabilities.region_is_independent,
            time_modes: capabilities
                .time_modes
                .iter()
                .copied()
                .map(time_mode_wire)
                .collect(),
            home_screen_restart_fields: fields(&capabilities.home_screen_restart_fields),
            application_relaunch_fields: fields(&capabilities.application_relaunch_fields),
            supported: capabilities
                .supported
                .as_ref()
                .map(|support| api::RegionalSupport {
                    languages: support.languages.clone(),
                    regions: support.regions.clone(),
                    language_regions: support.language_regions.as_ref().map(|entries| {
                        entries
                            .iter()
                            .map(|entry| api::RegionalLanguageRegions {
                                language: entry.language.clone(),
                                regions: entry.regions.clone(),
                            })
                            .collect()
                    }),
                    time_zones: support.time_zones.clone(),
                }),
            read_only_fields: Some(fields(&capabilities.read_only_fields)),
        },
    }
}

fn regional_changes_wire(source: &RegionalChanges) -> api::RegionalChanges {
    api::RegionalChanges {
        languages: source.languages.clone(),
        region: source.region.clone(),
        time_zone: source.time_zone.as_ref().map(time_zone_wire),
        clock: source.clock.as_ref().map(clock_wire),
    }
}

fn regional_effect(source: &RegionalEffect) -> api::RegionalEffect {
    api::RegionalEffect {
        restarts_home_screen: source.restarts_home_screen,
        relaunches_application: source.relaunches_application,
    }
}

fn time_zone_wire(source: &RegionalTimeZone) -> api::RegionalTimeZone {
    match source {
        RegionalTimeZone::Automatic => api::RegionalTimeZone {
            automatic: Some(true),
            identifier: None,
        },
        RegionalTimeZone::Identifier(identifier) => api::RegionalTimeZone {
            automatic: None,
            identifier: Some(identifier.clone()),
        },
    }
}

fn time_zone(source: &api::RegionalTimeZone) -> TrailResult<RegionalTimeZone> {
    match (source.automatic, &source.identifier) {
        (Some(true), None) => Ok(RegionalTimeZone::Automatic),
        (None | Some(false), Some(identifier)) => {
            Ok(RegionalTimeZone::Identifier(identifier.clone()))
        }
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "A time zone is either automatic or an IANA identifier.",
        )),
    }
}

fn clock_wire(source: &RegionalClock) -> api::RegionalClock {
    api::RegionalClock {
        mode: time_mode_wire(source.mode),
        custom_time: source.custom_time.map(|date| wire_date(date.into())),
    }
}

fn clock(source: &api::RegionalClock) -> TrailResult<RegionalClock> {
    let custom_time = source
        .custom_time
        .as_deref()
        .map(|text| {
            trail_diagnostics::dates::parse(text).ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The request body is not valid.",
                )
            })
        })
        .transpose()?;
    RegionalClock::new(time_mode(source.mode), custom_time)
}

fn platform_wire(source: RegionalPlatform) -> api::RegionalPlatform {
    match source {
        RegionalPlatform::IosSimulator => api::RegionalPlatform::IOSSimulator,
        RegionalPlatform::AndroidEmulator => api::RegionalPlatform::AndroidEmulator,
        RegionalPlatform::AndroidDevice => api::RegionalPlatform::AndroidDevice,
        RegionalPlatform::IosDevice => api::RegionalPlatform::IOSDevice,
    }
}
