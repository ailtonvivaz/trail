//! Language, region and time zone of an iOS Simulator.
//!
//! Language and region are the device's global preferences (`AppleLanguages`, `AppleLocale`), read
//! and written through `defaults` inside the guest so its `cfprefsd` sees every change (a plist
//! written from the host is overwritten by the daemon's cache). The time zone is the `TZ` of the
//! guest's `launchd_sim`. Apps and SpringBoard read all three when they start, so a change restarts
//! SpringBoard; the toolbox then reopens the app under test.
//!
//! The clock is the Mac's. A custom time is drawn on the status bar only (the status bar clock), in
//! the device's zone, kept moving while a Session is open.

use std::time::SystemTime;

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::IosSimulatorRegionalEnvironment;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalProviderOutcome, RegionalSettings, RegionalSupport,
    RegionalTimeMode, RegionalTimeZone, RegionalToolProvider, RegionalValidation, ToolCapabilityId, ToolSessionContext,
};

use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "regional");

#[async_trait]
impl RegionalToolProvider for IosSimulatorToolsProvider {
    async fn regional_settings(&self, context: &ToolSessionContext) -> TrailResult<RegionalSettings> {
        let udid = context.device_id().native_identifier();
        let environment = self.regional_environment();
        let (preferences, zone) =
            tokio::join!(global_preferences(&environment, udid), environment.time_zone(udid, None));
        let (languages, region) = languages_and_region(&preferences?);
        let time_zone = zone?;
        // The Simulator takes any region with any language; the three lists are the runtime's own.
        let offered = environment.supported_lists(udid).await;
        let clock = match self.status_bar_clock.shown_time(context.device_id()) {
            Some(shown) => RegionalClock::new(RegionalTimeMode::StatusBar, Some(shown))?,
            None => RegionalClock::AUTOMATIC,
        };
        Ok(RegionalSettings {
            languages,
            region,
            time_zone: time_zone.clone().map_or(RegionalTimeZone::Automatic, RegionalTimeZone::Identifier),
            effective_time_zone: time_zone.unwrap_or_else(mac_time_zone),
            clock,
            device_time: SystemTime::now(),
            capabilities: RegionalCapabilities::ios_simulator().with(offered.map(|offered| RegionalSupport {
                languages: offered.languages,
                regions: offered.regions,
                language_regions: None,
                time_zones: offered.time_zones,
            })),
        })
    }

    async fn apply_regional_changes(
        &self,
        changes: &RegionalChanges,
        current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<RegionalProviderOutcome> {
        if let Some(clock) = &changes.clock
            && !RegionalCapabilities::ios_simulator().time_modes.contains(&clock.mode)
        {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The iOS Simulator runs on the Mac's clock; a custom time goes on the status bar only.",
            )
            .detail("capability", ToolCapabilityId::Regional.as_str())
            .detail("mode", clock.mode.as_str()));
        }
        let udid = context.device_id().native_identifier();
        let environment = self.regional_environment();
        for arguments in preference_writes(changes, current) {
            let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
            let result = environment.spawn(udid, &arguments, None).await?;
            if !result.termination.succeeded() {
                return Err(IosSimulatorRegionalEnvironment::failed("change the language or region", &result));
            }
        }
        if let Some(time_zone) = &changes.time_zone {
            let identifier = match time_zone {
                RegionalTimeZone::Automatic => None,
                RegionalTimeZone::Identifier(identifier) => Some(identifier.as_str()),
            };
            environment.set_time_zone(identifier, context.device_id()).await?;
        }
        let restarts = changes.languages.is_some() || changes.region.is_some() || changes.time_zone.is_some();
        // Before the restart: the new SpringBoard reads the bar's time when it starts, and a change
        // sent while it restarts is lost (a cleared time stayed on the bar, iOS 27.2).
        self.apply_status_bar_time(changes, current, context).await?;
        if restarts {
            environment
                .restart_home_screen(udid, IosSimulatorRegionalEnvironment::SPRING_BOARD_RETURN_TIMEOUT, None)
                .await?;
        }
        LOG.info(
            "Applied regional change",
            &[
                ("device", LogValue::id(context.device_id().as_str())),
                ("languages", LogValue::public(changes.languages.is_some())),
                ("region", LogValue::public(changes.region.is_some())),
                ("timeZone", LogValue::public(changes.time_zone.is_some())),
                ("clock", LogValue::public(changes.clock.is_some())),
            ],
        );
        Ok(RegionalProviderOutcome { restarted_home_screen: restarts, ..RegionalProviderOutcome::IMMEDIATE })
    }
}

impl IosSimulatorToolsProvider {
    fn regional_environment(&self) -> IosSimulatorRegionalEnvironment {
        IosSimulatorRegionalEnvironment::new(&self.configuration, self.command_executor.clone())
    }

    /// Sets or clears the status bar time, or writes the one in place again in the device's new
    /// zone.
    async fn apply_status_bar_time(
        &self,
        changes: &RegionalChanges,
        current: &RegionalSettings,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        let time_zone = status_bar_time_zone(changes, current);
        let clock = &self.status_bar_clock;
        match &changes.clock {
            Some(change) if change.mode == RegionalTimeMode::StatusBar => match change.custom_time {
                Some(custom_time) => {
                    clock.set(custom_time, &time_zone, context.device_id(), context.generation()).await
                }
                None => Ok(()),
            },
            Some(change) if change.mode == RegionalTimeMode::Automatic => {
                if current.clock.mode == RegionalTimeMode::Automatic {
                    return Ok(());
                }
                clock.clear(context.device_id()).await
            }
            Some(_) => Ok(()),
            None => {
                if changes.time_zone.is_none() || current.clock.mode != RegionalTimeMode::StatusBar {
                    return Ok(());
                }
                clock.reformat(&time_zone, context.device_id()).await
            }
        }
    }
}

/// The Mac's zone, which a device without a `TZ` of its own follows; GMT when it cannot be read.
pub(crate) fn mac_time_zone() -> String {
    iana_time_zone::get_timezone().unwrap_or_else(|error| {
        LOG.debug("Could not read the Mac's time zone", &[("cause", LogValue::error(&error))]);
        "GMT".to_owned()
    })
}

/// The device's zone once `changes` are applied: the zone the bar shows the time in.
fn status_bar_time_zone(changes: &RegionalChanges, current: &RegionalSettings) -> String {
    match &changes.time_zone {
        Some(RegionalTimeZone::Automatic) => mac_time_zone(),
        Some(RegionalTimeZone::Identifier(identifier)) => identifier.clone(),
        None => current.effective_time_zone.clone(),
    }
}

/// The guest's global domain as a property list (`defaults export -g -`): one crossing for both
/// keys.
async fn global_preferences(
    environment: &IosSimulatorRegionalEnvironment,
    udid: &str,
) -> TrailResult<plist::Dictionary> {
    let result = environment.spawn(udid, &["defaults", "export", "-g", "-"], None).await?;
    if !result.termination.succeeded() {
        return Err(IosSimulatorRegionalEnvironment::failed("read the language and region", &result));
    }
    global_preferences_from_export(&result.standard_output)
}

fn global_preferences_from_export(output: &str) -> TrailResult<plist::Dictionary> {
    let invalid = || {
        TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The iOS Simulator's global preferences are not a property list.",
        )
        .detail("output", output.chars().take(200).collect::<String>())
    };
    let value: plist::Value = plist::from_bytes(output.as_bytes()).map_err(|error| {
        LOG.debug("The global preferences did not parse", &[("cause", LogValue::error(&error))]);
        invalid()
    })?;
    value.into_dictionary().ok_or_else(invalid)
}

/// The languages, normalized, and the region of `AppleLocale` (or of the first language when the
/// device has no `AppleLocale`). A device that never had a language chosen runs in English.
pub(crate) fn languages_and_region(preferences: &plist::Dictionary) -> (Vec<String>, Option<String>) {
    let raw: Option<Vec<&str>> = preferences
        .get("AppleLanguages")
        .and_then(plist::Value::as_array)
        .and_then(|values| values.iter().map(plist::Value::as_string).collect());
    let mut languages: Vec<String> = Vec::new();
    for language in raw.unwrap_or_default() {
        match RegionalValidation::normalized_language(language) {
            Ok(normalized) => {
                if !languages.contains(&normalized) {
                    languages.push(normalized);
                }
            }
            Err(error) => LOG.debug(
                "Skipping a device language Trail does not take",
                &[("language", LogValue::private(language)), ("cause", LogValue::error(&error))],
            ),
        }
    }
    if languages.is_empty() {
        LOG.debug("No AppleLanguages on the device; reporting English", &[]);
        languages.push("en".to_owned());
    }
    let region = preferences
        .get("AppleLocale")
        .and_then(plist::Value::as_string)
        .and_then(RegionalValidation::region_from_apple_locale)
        .or_else(|| languages.first().and_then(|language| language_region(language)));
    (languages, region)
}

/// The region subtag of a BCP 47 tag, when it names one.
fn language_region(language: &str) -> Option<String> {
    language
        .split('-')
        .skip(1)
        .take_while(|subtag| subtag.len() > 1)
        .find(|subtag| {
            (subtag.len() == 2 && subtag.bytes().all(|byte| byte.is_ascii_alphabetic()))
                || (subtag.len() == 3 && subtag.bytes().all(|byte| byte.is_ascii_digit()))
        })
        .map(str::to_uppercase)
}

/// The `defaults write` calls for `changes`: the language list, and `AppleLocale` whenever the
/// first language or the region changes (the locale carries both).
fn preference_writes(changes: &RegionalChanges, current: &RegionalSettings) -> Vec<Vec<String>> {
    let words = |words: &[&str]| words.iter().map(|word| (*word).to_owned()).collect::<Vec<_>>();
    let mut writes = Vec::new();
    if let Some(languages) = &changes.languages {
        let mut write = words(&["defaults", "write", "-g", "AppleLanguages", "-array"]);
        write.extend(languages.iter().cloned());
        writes.push(write);
    }
    if changes.languages.is_some() || changes.region.is_some() {
        let languages = changes.languages.as_ref().unwrap_or(&current.languages);
        let language = languages.first().map_or("en", String::as_str);
        let region = changes.region.as_deref().or(current.region.as_deref());
        let mut write = words(&["defaults", "write", "-g", "AppleLocale", "-string"]);
        write.push(RegionalValidation::apple_locale(language, region));
        writes.push(write);
    }
    writes
}
