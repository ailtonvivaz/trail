use std::sync::Arc;
use std::time::{Duration, UNIX_EPOCH};

use trail_android_runner::AndroidRunnerRegionalSupported;
use trail_tools::{
    RegionalCapabilities, RegionalChanges, RegionalClock, RegionalSupport, RegionalTimeMode, RegionalTimeZone,
    ToolCapabilityId, ToolCapabilityStatus,
};

use super::support::{FakeAdb, FakeRunner, Session, on_device, output, provider, toolbox};
use crate::regional::{
    REGIONAL_READ_SEPARATOR, languages_and_region, parse_regional_environment, regional_read_script,
    regional_write_script, validated_regional_script,
};

fn read_output(auto_zone: &str, auto_time: &str, zone: &str, epoch: u64) -> String {
    format!("{}\n", [auto_zone, auto_time, zone, &epoch.to_string()].join(&format!("\n{REGIONAL_READ_SEPARATOR}\n")))
}

fn at(seconds: u64) -> std::time::SystemTime {
    UNIX_EPOCH + Duration::from_secs(seconds)
}

fn zone_change(identifier: &str) -> RegionalChanges {
    RegionalChanges { time_zone: Some(RegionalTimeZone::Identifier(identifier.to_owned())), ..Default::default() }
}

fn languages_change(languages: &[&str]) -> RegionalChanges {
    RegionalChanges {
        languages: Some(languages.iter().map(|language| (*language).to_owned()).collect()),
        ..Default::default()
    }
}

/// An adb whose shell answers the settings read, and takes every write.
fn adb_reading(read: String) -> Arc<FakeAdb> {
    let adb = FakeAdb::new();
    adb.script(on_device(&["shell", &regional_read_script()]), [output(&read)]);
    adb
}

fn shell_writes(adb: &FakeAdb) -> Vec<String> {
    adb.arguments()
        .into_iter()
        .filter_map(|arguments| arguments.get(3).filter(|script| script.starts_with("settings put")).cloned())
        .collect()
}

fn owned(values: &[&str]) -> Vec<String> {
    values.iter().map(|value| (*value).to_owned()).collect()
}

#[test]
fn automatic_zone_and_clock_read_as_automatic() {
    let parsed = parse_regional_environment(&read_output("1", "1", "America/Sao_Paulo", 1_700_000_000)).unwrap();

    assert!(parsed.auto_time_zone && parsed.auto_time);
    assert_eq!(parsed.time_zone, "America/Sao_Paulo");
    assert_eq!(parsed.device_time, at(1_700_000_000));
}

#[test]
fn manual_zone_and_clock_read_as_manual() {
    let parsed = parse_regional_environment(&read_output("0", "0", "Asia/Tokyo", 5)).unwrap();

    assert!(!parsed.auto_time_zone && !parsed.auto_time);
    assert_eq!(parsed.time_zone, "Asia/Tokyo");
}

#[test]
fn a_setting_never_written_reads_as_automatic() {
    let parsed = parse_regional_environment(&read_output("null", "", "UTC", 5)).unwrap();

    assert!(parsed.auto_time_zone && parsed.auto_time);
}

#[test]
fn an_unreadable_shell_answer_is_refused() {
    assert!(parse_regional_environment("nonsense").is_err());
}

#[test]
fn locales_are_normalized_and_the_region_comes_from_the_first() {
    let (languages, region) = languages_and_region(&owned(&["pt_BR", "zz-ZZ-bogus", "en-US", "pt-BR"]));

    assert_eq!(languages, ["pt-BR", "en-US"]);
    assert_eq!(region.as_deref(), Some("BR"));
    assert_eq!(languages_and_region(&[]).0, ["en"]);
}

#[test]
fn extension_and_private_use_subtags_are_dropped() {
    let (languages, region) =
        languages_and_region(&owned(&["pt-BR-u-mu-celsius", "en-US-x-lvariant-POSIX", "de-DE-t-en"]));

    assert_eq!(languages, ["pt-BR", "en-US", "de-DE"]);
    assert_eq!(region.as_deref(), Some("BR"));
}

#[test]
fn zone_and_clock_changes_become_shell_commands() {
    let script = |changes: &RegionalChanges| regional_write_script(changes).unwrap();
    let automatic_zone = RegionalChanges { time_zone: Some(RegionalTimeZone::Automatic), ..Default::default() };
    let clock =
        |mode, time| RegionalChanges { clock: Some(RegionalClock::new(mode, time).unwrap()), ..Default::default() };

    assert_eq!(
        script(&zone_change("America/Sao_Paulo")).as_deref(),
        Some("settings put global auto_time_zone 0 && cmd alarm set-timezone 'America/Sao_Paulo'")
    );
    assert_eq!(script(&automatic_zone).as_deref(), Some("settings put global auto_time_zone 1"));
    assert_eq!(script(&clock(RegionalTimeMode::Automatic, None)).as_deref(), Some("settings put global auto_time 1"));
    let manual = clock(RegionalTimeMode::Manual, Some(at(1_700_000_000) + Duration::from_millis(500)));
    assert_eq!(
        script(&manual).as_deref(),
        Some(
            "settings put global auto_time 0 && { cmd alarm set-time 1700000000500 || { settings put global auto_time 1; false; }; }"
        )
    );
    assert_eq!(script(&languages_change(&["en"])), None);
}

#[test]
fn an_unknown_or_shell_unsafe_zone_is_refused() {
    for bad in ["Mars/Base", "UTC'; reboot; '", ""] {
        assert!(regional_write_script(&zone_change(bad)).is_err(), "{bad:?}");
    }
}

#[test]
fn the_preview_refuses_what_the_apply_refuses() {
    let region = RegionalChanges { region: Some("PT".to_owned()), ..Default::default() };

    assert!(validated_regional_script(&region).is_err());
    assert!(validated_regional_script(&zone_change("Mars/Base")).is_err());
    assert!(validated_regional_script(&languages_change(&["en"])).is_ok());
}

#[test]
fn regional_is_ready_only_with_the_runner_and_adb() {
    let provider = provider(FakeAdb::new());

    let ready = provider.regional_capability(true);
    assert_eq!(ready.status, ToolCapabilityStatus::Ready);
    let ids: Vec<&str> = ready.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(ids, ["get", "set"]);
    let missing = provider.regional_capability(false);
    assert_eq!(missing.status, ToolCapabilityStatus::Unavailable);
    assert_eq!(
        missing.diagnostic.map(|diagnostic| diagnostic.code),
        Some("android_regional_runner_unavailable".to_owned())
    );
}

#[tokio::test]
async fn the_catalog_follows_the_runners_regional_probe() {
    for supported in [true, false] {
        let session = Session::open_with(FakeRunner { regional_supported: supported, ..Default::default() }).await;
        let toolbox = toolbox(provider(FakeAdb::new()));

        let report = toolbox.capabilities(session.handle.access()).await.unwrap();

        let regional = report.capabilities.iter().find(|c| c.id == ToolCapabilityId::Regional).unwrap();
        let expected = if supported { ToolCapabilityStatus::Ready } else { ToolCapabilityStatus::Unavailable };
        assert_eq!(regional.status, expected);
    }
}

#[tokio::test]
async fn a_read_reports_languages_region_zone_and_clock() {
    let adb = adb_reading(read_output("0", "1", "Asia/Tokyo", 1_700_000_000));
    let runner = FakeRunner { locales: owned(&["en-GB", "pt-BR"]).into(), ..Default::default() };
    let session = Session::open_with(runner).await;

    let settings = toolbox(provider(adb)).regional_settings(session.handle.access()).await.unwrap().settings;

    assert_eq!(settings.languages, ["en-GB", "pt-BR"]);
    assert_eq!(settings.region.as_deref(), Some("GB"));
    assert_eq!(settings.time_zone, RegionalTimeZone::Identifier("Asia/Tokyo".to_owned()));
    assert_eq!(settings.effective_time_zone, "Asia/Tokyo");
    assert_eq!(settings.clock, RegionalClock::new(RegionalTimeMode::Automatic, None).unwrap());
    assert_eq!(settings.device_time, at(1_700_000_000));
    // The Runner has no lists to give: the read still succeeds, without `supported`.
    assert_eq!(settings.capabilities, RegionalCapabilities::android_emulator());
}

#[tokio::test]
async fn the_devices_own_lists_land_in_the_supported_capabilities() {
    let adb = adb_reading(read_output("1", "1", "UTC", 1_700_000_000));
    let languages = owned(&["en-US", "pt-BR"]);
    let time_zones = owned(&["America/Sao_Paulo", "Asia/Tokyo"]);
    let runner = FakeRunner {
        supported_lists: Some(AndroidRunnerRegionalSupported {
            languages: languages.clone(),
            time_zones: time_zones.clone(),
        }),
        ..Default::default()
    };
    let session = Session::open_with(runner).await;

    let settings = toolbox(provider(adb)).regional_settings(session.handle.access()).await.unwrap().settings;

    let supported = RegionalSupport { languages: Some(languages), time_zones: Some(time_zones), ..Default::default() };
    assert_eq!(settings.capabilities, RegionalCapabilities::android_emulator().with(Some(supported)));
}

#[tokio::test]
async fn a_language_goes_to_the_runner_and_a_zone_to_the_shell() {
    let adb = adb_reading(read_output("1", "1", "UTC", 1_700_000_000));
    let session = Session::open().await;
    let changes = RegionalChanges {
        time_zone: Some(RegionalTimeZone::Identifier("America/Sao_Paulo".to_owned())),
        ..languages_change(&["pt-BR", "en-US"])
    };

    let result = toolbox(provider(adb.clone()))
        .apply_regional_changes(&changes, Vec::new(), session.handle.access())
        .await
        .unwrap();

    assert_eq!(*session.runner.locale_writes.lock().unwrap(), [owned(&["pt-BR", "en-US"])]);
    assert_eq!(
        shell_writes(&adb),
        ["settings put global auto_time_zone 0 && cmd alarm set-timezone 'America/Sao_Paulo'"]
    );
    assert!(result.effect.is_immediate());
    assert!(!result.receipt.restarted_home_screen);
    assert_eq!(result.settings.languages, ["pt-BR", "en-US"]);
}

#[tokio::test]
async fn a_region_alone_or_a_bad_zone_writes_nothing() {
    let region = RegionalChanges { region: Some("GB".to_owned()), ..Default::default() };
    for changes in [region, zone_change("Mars/Base")] {
        let adb = adb_reading(read_output("1", "1", "UTC", 1));
        let session = Session::open().await;

        let applied =
            toolbox(provider(adb.clone())).apply_regional_changes(&changes, Vec::new(), session.handle.access()).await;

        assert!(applied.is_err());
        assert!(session.runner.locale_writes.lock().unwrap().is_empty());
        assert!(shell_writes(&adb).is_empty());
    }
}
