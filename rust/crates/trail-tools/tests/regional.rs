//! Regional values: normalization, validation against capabilities, wire forms and effects.

mod support;

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use support::text;
use trail_base::TrailErrorCode;
use trail_tools::*;

use RegionalTimeMode as Mode;

fn at(seconds: u64) -> SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

fn custom(mode: Mode, seconds: u64) -> RegionalClock {
    RegionalClock::new(mode, Some(at(seconds))).unwrap()
}

fn languages(values: &[&str]) -> RegionalChanges {
    RegionalChanges {
        languages: Some(values.iter().map(|&v| v.to_owned()).collect()),
        ..Default::default()
    }
}

fn region(value: &str) -> RegionalChanges {
    RegionalChanges {
        region: text(value),
        ..Default::default()
    }
}

fn zone(value: &str) -> RegionalChanges {
    RegionalChanges {
        time_zone: Some(RegionalTimeZone::Identifier(value.to_owned())),
        ..Default::default()
    }
}

fn clock(value: RegionalClock) -> RegionalChanges {
    RegionalChanges {
        clock: Some(value),
        ..Default::default()
    }
}

#[test]
fn languages_normalize_to_canonical_bcp_47() {
    let normalized = RegionalValidation::normalized_language;
    assert_eq!(normalized("pt_br").unwrap(), "pt-BR");
    assert_eq!(normalized("zh-hans-cn").unwrap(), "zh-Hans-CN");
    assert_eq!(normalized("en").unwrap(), "en");
    assert_eq!(normalized("es-419").unwrap(), "es-419");
    for invalid in ["", "xx-YY", "en-US-x-private", "pt-BR-u-ca-buddhist", "123"] {
        assert!(normalized(invalid).is_err(), "{invalid}");
    }
}

#[test]
fn regions_and_time_zones_are_checked_against_the_lists() {
    assert_eq!(RegionalValidation::normalized_region("br").unwrap(), "BR");
    assert_eq!(RegionalValidation::normalized_region("419").unwrap(), "419");
    assert!(RegionalValidation::normalized_region("XQ").is_err());
    let zone = RegionalValidation::validated_time_zone;
    assert_eq!(zone("America/Sao_Paulo").unwrap(), "America/Sao_Paulo");
    assert_eq!(zone("UTC").unwrap(), "UTC");
    assert!(zone("Mars/Base").is_err());
    assert!(zone(" ").is_err());
}

#[test]
fn apple_locale_joins_the_language_with_the_region_and_back() {
    let locale = RegionalValidation::apple_locale;
    assert_eq!(locale("pt-BR", Some("PT")), "pt_PT");
    assert_eq!(locale("pt-BR", None), "pt_BR");
    assert_eq!(locale("zh-Hans-CN", None), "zh-Hans_CN");
    assert_eq!(locale("en", None), "en");
    let region = RegionalValidation::region_from_apple_locale;
    assert_eq!(region("pt_BR"), text("BR"));
    assert_eq!(region("en_US@rg=gbzzzz"), text("US"));
    assert_eq!(region("zh-Hans_CN"), text("CN"));
    assert_eq!(region("pt"), None);
}

#[test]
fn a_change_set_is_validated_against_what_the_platform_takes() {
    let ios = RegionalCapabilities::ios_simulator();
    let android = RegionalCapabilities::android_emulator();
    let validated = RegionalValidation::validated;

    assert!(validated(&RegionalChanges::default(), &ios).is_err());
    assert!(validated(&languages(&[]), &ios).is_err());
    assert!(validated(&languages(&["pt-BR", "pt_br"]), &ios).is_err());

    let error = validated(&region("BR"), &android).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);

    let error = validated(&clock(custom(Mode::Application, 0)), &ios).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);

    let mut asked = languages(&["pt_br", "en"]);
    asked.region = text("br");
    asked.time_zone = zone("Asia/Tokyo").time_zone;
    let mut expected = languages(&["pt-BR", "en"]);
    expected.region = text("BR");
    expected.time_zone = zone("Asia/Tokyo").time_zone;
    assert_eq!(validated(&asked, &ios).unwrap(), expected);
}

#[test]
fn a_physical_android_device_takes_a_manual_time_and_a_zone() {
    let device = RegionalCapabilities::android_device();
    let validated = RegionalValidation::validated;
    let manual = clock(custom(Mode::Manual, 0));
    assert_eq!(validated(&manual, &device).unwrap(), manual);
    let error = validated(&clock(custom(Mode::StatusBar, 0)), &device).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(validated(&zone("Asia/Tokyo"), &device).unwrap(), zone("Asia/Tokyo"));
    assert_eq!(device.platform, RegionalPlatform::AndroidDevice);
}

#[test]
fn a_custom_time_is_required_exactly_when_the_mode_is_not_automatic() {
    assert!(RegionalClock::new(Mode::StatusBar, None).is_err());
    assert!(RegionalClock::new(Mode::Automatic, Some(SystemTime::now())).is_err());
    assert_eq!(
        RegionalClock::new(Mode::Automatic, None).unwrap(),
        RegionalClock::AUTOMATIC
    );
    assert!(serde_json::from_str::<RegionalClock>(r#"{"mode":"manual"}"#).is_err());
}

#[test]
fn a_time_zone_encodes_as_automatic_or_an_identifier() {
    for zone in [
        RegionalTimeZone::Automatic,
        RegionalTimeZone::Identifier("Europe/Lisbon".to_owned()),
    ] {
        let data = serde_json::to_string(&zone).unwrap();
        assert_eq!(serde_json::from_str::<RegionalTimeZone>(&data).unwrap(), zone);
    }
    assert!(serde_json::from_str::<RegionalTimeZone>("{}").is_err());
}

fn settings(capabilities: RegionalCapabilities, current_clock: RegionalClock) -> RegionalSettings {
    RegionalSettings {
        languages: vec!["pt-BR".to_owned()],
        region: text("BR"),
        time_zone: RegionalTimeZone::Automatic,
        effective_time_zone: "America/Sao_Paulo".to_owned(),
        clock: current_clock,
        device_time: at(1_790_000_000),
        capabilities,
    }
}

#[test]
fn ios_restarts_the_home_screen_for_language_region_and_zone() {
    let current = settings(RegionalCapabilities::ios_simulator(), RegionalClock::AUTOMATIC);
    let restart = RegionalEffect {
        restarts_home_screen: true,
        relaunches_application: true,
    };
    let reopen = RegionalEffect {
        restarts_home_screen: false,
        relaunches_application: true,
    };
    let predict = RegionalEffect::predict;
    assert_eq!(predict(&current, &languages(&["en-US"])), restart);
    assert_eq!(predict(&current, &region("PT")), restart);
    assert_eq!(predict(&current, &zone("Asia/Tokyo")), restart);
    // Unchanged values count for nothing.
    let mut same = languages(&["pt-BR"]);
    same.region = text("BR");
    assert_eq!(predict(&current, &same), RegionalEffect::IMMEDIATE);

    let status_bar = clock(custom(Mode::StatusBar, 1_800_000_000));
    assert_eq!(predict(&current, &status_bar), RegionalEffect::IMMEDIATE);
    let in_app = custom(Mode::Application, 1_800_000_000);
    assert_eq!(predict(&current, &clock(in_app)), reopen);
    let from_app = settings(RegionalCapabilities::ios_simulator(), in_app);
    assert_eq!(predict(&from_app, &clock(RegionalClock::AUTOMATIC)), reopen);
}

#[test]
fn android_applies_everything_live() {
    let current = settings(RegionalCapabilities::android_emulator(), RegionalClock::AUTOMATIC);
    let mut changes = languages(&["en-US"]);
    changes.time_zone = zone("Asia/Tokyo").time_zone;
    changes.clock = Some(custom(Mode::Manual, 0));
    assert_eq!(
        RegionalEffect::predict(&current, &changes),
        RegionalEffect::IMMEDIATE
    );
    let data = serde_json::to_string(&current).unwrap();
    assert_eq!(serde_json::from_str::<RegionalSettings>(&data).unwrap(), current);
}
