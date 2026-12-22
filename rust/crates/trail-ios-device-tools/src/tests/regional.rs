//! Language, region and time zone over a scripted lockdown.

use std::collections::HashMap;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode};
use trail_ios_device_contracts::*;
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalField, RegionalPlatform, RegionalSettings,
    RegionalTimeZone,
};

use crate::IosDeviceToolsProvider;
use crate::regional::{IosDeviceRegionalPacing, resolve_language};

fn strings(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

/// A scripted lockdown: writes land in `values` like the device accepting them.
struct FakeRegionalLockdown {
    state: Mutex<(IosDeviceRegionalValues, Vec<[Option<String>; 2]>)>,
}

impl Default for FakeRegionalLockdown {
    fn default() -> Self {
        let values = IosDeviceRegionalValues {
            language: Some("pt-BR".into()),
            locale: Some("pt_BR".into()),
            time_zone: Some("America/Sao_Paulo".into()),
            supported_locales: Some(strings(&["pt_BR", "pt_PT", "en_US", "en_GB", "en_BR"])),
            supported_languages: Some(strings(&["pt-BR", "pt-PT", "en-US", "en", "it"])),
        };
        Self { state: Mutex::new((values, Vec::new())) }
    }
}

impl FakeRegionalLockdown {
    fn state(&self) -> MutexGuard<'_, (IosDeviceRegionalValues, Vec<[Option<String>; 2]>)> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn writes(&self) -> Vec<[Option<String>; 2]> {
        self.state().1.clone()
    }

    fn values(&self) -> IosDeviceRegionalValues {
        self.state().0.clone()
    }
}

#[async_trait]
impl IosDeviceRegionalServices for FakeRegionalLockdown {
    async fn read_regional(&self) -> Result<IosDeviceRegionalValues, IosDeviceServiceFailure> {
        Ok(self.values())
    }

    async fn write_regional(
        &self,
        language: Option<&str>,
        locale: Option<&str>,
    ) -> Result<(), IosDeviceServiceFailure> {
        let mut state = self.state();
        state.1.push([language.map(str::to_owned), locale.map(str::to_owned)]);
        if let Some(language) = language {
            state.0.language = Some(language.to_owned());
        }
        if let Some(locale) = locale {
            state.0.locale = Some(locale.to_owned());
        }
        Ok(())
    }
}

/// Answers fixed values and accepts every write without applying it.
struct FixedLockdown(IosDeviceRegionalValues);

#[async_trait]
impl IosDeviceRegionalServices for FixedLockdown {
    async fn read_regional(&self) -> Result<IosDeviceRegionalValues, IosDeviceServiceFailure> {
        Ok(self.0.clone())
    }

    async fn write_regional(&self, _: Option<&str>, _: Option<&str>) -> Result<(), IosDeviceServiceFailure> {
        Ok(())
    }
}

fn fixed(time_zone: Option<&str>) -> FixedLockdown {
    FixedLockdown(IosDeviceRegionalValues {
        language: Some("pt-BR".into()),
        locale: Some("pt_BR".into()),
        time_zone: time_zone.map(str::to_owned),
        supported_locales: None,
        supported_languages: None,
    })
}

const INSTANT: IosDeviceRegionalPacing = IosDeviceRegionalPacing { spring_board_settle: Duration::ZERO };

async fn current(lockdown: &FakeRegionalLockdown) -> RegionalSettings {
    IosDeviceToolsProvider::read_regional_settings(lockdown, UNIX_EPOCH).await.unwrap()
}

fn languages(values: &[&str]) -> RegionalChanges {
    RegionalChanges { languages: Some(strings(values)), ..RegionalChanges::default() }
}

fn region(value: &str) -> RegionalChanges {
    RegionalChanges { region: Some(value.into()), ..RegionalChanges::default() }
}

fn zone(value: RegionalTimeZone) -> RegionalChanges {
    RegionalChanges { time_zone: Some(value), ..RegionalChanges::default() }
}

fn write(language: Option<&str>, locale: Option<&str>) -> [Option<String>; 2] {
    [language.map(str::to_owned), locale.map(str::to_owned)]
}

fn told<T: std::fmt::Debug>(result: Result<T, IosDeviceCallError>) -> TrailError {
    match result {
        Err(IosDeviceCallError::Trail(error)) => error,
        other => panic!("expected a told error, got {other:?}"),
    }
}

#[tokio::test]
async fn reading_reports_one_language_the_region_of_locale_and_the_zone_in_effect() {
    let settings = current(&FakeRegionalLockdown::default()).await;
    assert_eq!(settings.languages, ["pt-BR"]);
    assert_eq!(settings.region.as_deref(), Some("BR"));
    assert_eq!(settings.time_zone, RegionalTimeZone::Identifier("America/Sao_Paulo".into()));
    assert_eq!(settings.effective_time_zone, "America/Sao_Paulo");
    assert_eq!(settings.clock, RegionalClock::AUTOMATIC);
    assert_eq!(settings.capabilities.platform, RegionalPlatform::IosDevice);
}

#[tokio::test]
async fn the_iphones_own_lists_become_what_the_client_offers() {
    let settings = current(&FakeRegionalLockdown::default()).await;
    let support = settings.capabilities.supported.unwrap();
    assert_eq!(support.languages, Some(strings(&["pt-BR", "pt-PT", "en-US", "en", "it"])));
    let regions: HashMap<String, Vec<String>> =
        support.language_regions.unwrap_or_default().into_iter().map(|entry| (entry.language, entry.regions)).collect();
    assert_eq!(regions["pt"], ["BR", "PT"]);
    let mut english = regions["en"].clone();
    english.sort();
    assert_eq!(english, ["BR", "GB", "US"]);
    assert_eq!(support.regions, Some(strings(&["BR", "GB", "PT", "US"])));
    assert_eq!(support.time_zones, None);
}

#[tokio::test]
async fn the_time_zone_of_a_physical_iphone_is_read_only_and_no_list_of_zones_is_offered() {
    let settings = current(&FakeRegionalLockdown::default()).await;
    assert_eq!(settings.capabilities.read_only_fields, [RegionalField::TimeZone]);
    let support = settings.capabilities.supported.unwrap();
    assert_eq!(support.time_zones, None);
    assert!(support.languages.is_some());
    for other in [
        RegionalCapabilities::ios_simulator(),
        RegionalCapabilities::android_emulator(),
        RegionalCapabilities::android_device(),
    ] {
        assert!(other.read_only_fields.is_empty());
    }
}

#[tokio::test]
async fn a_device_with_no_time_zone_is_a_protocol_mismatch_not_a_guess() {
    let error = told(IosDeviceToolsProvider::read_regional_settings(&fixed(None), SystemTime::now()).await);
    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

#[tokio::test]
async fn a_language_change_writes_only_language_waits_and_reports_the_restart() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let outcome =
        IosDeviceToolsProvider::apply_regional(&languages(&["en-US"]), &settings, &lockdown, INSTANT).await.unwrap();
    assert!(outcome.restarted_home_screen);
    assert_eq!(lockdown.writes(), [write(Some("en-US"), None)]);
    assert_eq!(lockdown.values().locale.as_deref(), Some("pt_BR"));
}

#[tokio::test]
async fn a_region_change_writes_locale_from_the_current_language_and_does_not_restart() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let outcome = IosDeviceToolsProvider::apply_regional(&region("PT"), &settings, &lockdown, INSTANT).await.unwrap();
    assert!(!outcome.restarted_home_screen);
    assert_eq!(lockdown.writes(), [write(None, Some("pt_PT"))]);
}

#[tokio::test]
async fn a_region_the_device_does_not_list_with_the_language_is_refused_before_anything_is_written() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let error = told(IosDeviceToolsProvider::apply_regional(&region("US"), &settings, &lockdown, INSTANT).await);
    assert_eq!(error.detail_value("reason"), Some("ios_device_region_unsupported_for_language"));
    assert!(lockdown.writes().is_empty());
}

#[tokio::test]
async fn the_preview_refuses_what_the_apply_refuses() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let support = settings.capabilities.supported.as_ref();
    let validate = |changes: &RegionalChanges| IosDeviceToolsProvider::validate_regional(changes, &settings, support);
    let reason = |changes: &RegionalChanges| validate(changes).unwrap_err().detail_value("reason").map(str::to_owned);
    assert_eq!(reason(&region("US")).as_deref(), Some("ios_device_region_unsupported_for_language"));
    assert_eq!(reason(&languages(&["xx"])).as_deref(), Some("ios_device_language_unsupported"));
    for value in [RegionalTimeZone::Automatic, RegionalTimeZone::Identifier("America/New_York".into())] {
        assert_eq!(reason(&zone(value)).as_deref(), Some("ios_device_time_zone_not_settable"));
    }
    let (_, locale) = validate(&region("PT")).unwrap();
    assert_eq!(locale.as_deref(), Some("pt_PT"));
}

#[tokio::test]
async fn a_language_is_written_as_the_device_lists_it() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    IosDeviceToolsProvider::apply_regional(&languages(&["it-IT"]), &settings, &lockdown, INSTANT).await.unwrap();
    assert_eq!(lockdown.writes(), [write(Some("it"), None)]);
    assert_eq!(resolve_language("en-US", Some(&strings(&["en-US", "en"]))).unwrap(), "en-US");
    assert_eq!(resolve_language("zh-Hans-CN", Some(&strings(&["zh-Hans", "zh"]))).unwrap(), "zh-Hans");
    assert_eq!(resolve_language("xx-YY", None).unwrap(), "xx-YY");
}

#[tokio::test]
async fn a_language_the_device_does_not_list_is_refused_before_anything_is_written() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let error = told(IosDeviceToolsProvider::apply_regional(&languages(&["tlh"]), &settings, &lockdown, INSTANT).await);
    assert_eq!(error.detail_value("reason"), Some("ios_device_language_unsupported"));
    assert!(lockdown.writes().is_empty());
}

#[tokio::test]
async fn a_language_the_device_accepted_but_does_not_report_is_an_unknown_outcome() {
    let settings = current(&FakeRegionalLockdown::default()).await;
    let stubborn = fixed(Some("America/Sao_Paulo"));
    let error =
        told(IosDeviceToolsProvider::apply_regional(&languages(&["en-US"]), &settings, &stubborn, INSTANT).await);
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}

#[tokio::test]
async fn a_language_and_a_region_together_are_one_write() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let changes = RegionalChanges { region: Some("GB".into()), ..languages(&["en-US"]) };
    IosDeviceToolsProvider::apply_regional(&changes, &settings, &lockdown, INSTANT).await.unwrap();
    assert_eq!(lockdown.writes(), [write(Some("en-US"), Some("en_GB"))]);
}

#[tokio::test]
async fn a_time_zone_change_is_refused_before_the_device_is_touched() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let new_york = RegionalTimeZone::Identifier("America/New_York".into());
    let changes = [
        zone(new_york.clone()),
        zone(RegionalTimeZone::Automatic),
        RegionalChanges { time_zone: Some(new_york), ..languages(&["en-US"]) },
        RegionalChanges { time_zone: Some(RegionalTimeZone::Automatic), ..region("PT") },
    ];
    for change in changes {
        let error = told(IosDeviceToolsProvider::apply_regional(&change, &settings, &lockdown, INSTANT).await);
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert_eq!(error.detail_value("reason"), Some("ios_device_time_zone_not_settable"));
    }
    assert!(lockdown.writes().is_empty());
}

#[tokio::test]
async fn more_than_one_language_is_refused_before_the_device_is_touched() {
    let lockdown = FakeRegionalLockdown::default();
    let settings = current(&lockdown).await;
    let result =
        IosDeviceToolsProvider::apply_regional(&languages(&["en-US", "pt-BR"]), &settings, &lockdown, INSTANT).await;
    assert!(result.is_err());
    assert!(lockdown.writes().is_empty());
}
