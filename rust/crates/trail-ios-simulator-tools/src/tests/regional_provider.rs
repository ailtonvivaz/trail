use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use tempfile::TempDir;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_ios_guest::{
    IosSimulatorStatusBarClock, IosSimulatorStatusBarOverriding, IosSimulatorTimeZoneFiles, IosSimulatorTimeZoneRecord,
};
use trail_ios_toolchain::SimulatorCommand;
use trail_tools::{RegionalChanges, RegionalClock, RegionalTimeMode, RegionalTimeZone, TrailToolbox};

use crate::IosSimulatorToolsProvider;
use crate::regional::languages_and_region;
use crate::tests::support::{ScriptedExecutor, Session, configuration, exited, success, toolbox, words};

const UDID: &str = "IOS-REGIONAL-TEST";

/// 2026-12-24 21:41 UTC.
fn evening() -> SystemTime {
    SystemTime::UNIX_EPOCH + Duration::from_secs(1_798_148_460)
}

struct GuestState {
    languages: Option<Vec<String>>,
    apple_locale: Option<String>,
    time_zone: Option<String>,
    spring_board_pid: u32,
    fail_writes: bool,
}

/// A Simulator guest in memory: its global preferences, `launchd_sim`'s `TZ`, and SpringBoard,
/// whose pid changes on each kickstart.
fn guest(
    languages: Option<&[&str]>,
    apple_locale: Option<&str>,
    time_zone: Option<&str>,
    fail_writes: bool,
) -> Arc<ScriptedExecutor> {
    let mut state = GuestState {
        languages: languages.map(words),
        apple_locale: apple_locale.map(str::to_owned),
        time_zone: time_zone.map(str::to_owned),
        spring_board_pid: 100,
        fail_writes,
    };
    ScriptedExecutor::new(move |command: &SimulatorCommand| {
        let arguments = &command.arguments;
        if !arguments.starts_with(&words(&["simctl", "spawn"])) || arguments.len() <= 3 {
            return Ok(success(""));
        }
        let run: Vec<&str> = arguments[3..].iter().map(String::as_str).collect();
        Ok(match run.as_slice() {
            ["defaults", "export", "-g", "-"] => {
                let mut domain = plist::Dictionary::new();
                if let Some(languages) = &state.languages {
                    let values = languages.iter().map(|language| plist::Value::from(language.as_str()));
                    domain.insert("AppleLanguages".to_owned(), plist::Value::Array(values.collect()));
                }
                if let Some(locale) = &state.apple_locale {
                    domain.insert("AppleLocale".to_owned(), plist::Value::from(locale.as_str()));
                }
                let mut data = Vec::new();
                plist::Value::Dictionary(domain).to_writer_xml(&mut data).unwrap();
                success(&String::from_utf8(data).unwrap())
            }
            ["defaults", "write", "-g", key, _, values @ ..] => {
                if state.fail_writes {
                    return Ok(exited(1, "", "denied"));
                }
                if *key == "AppleLanguages" {
                    state.languages = Some(words(values));
                }
                if *key == "AppleLocale" {
                    state.apple_locale = values.first().map(|value| (*value).to_owned());
                }
                success("")
            }
            ["launchctl", "getenv", "TZ"] => {
                success(&state.time_zone.as_ref().map_or_else(String::new, |zone| format!("{zone}\n")))
            }
            ["launchctl", "setenv", "TZ", zone] => {
                state.time_zone = Some((*zone).to_owned());
                success("")
            }
            ["launchctl", "unsetenv", "TZ"] => {
                state.time_zone = None;
                success("")
            }
            ["launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"] => {
                state.spring_board_pid += 1;
                success("")
            }
            ["launchctl", "print", "system/com.apple.SpringBoard"] => success(&format!(
                "system/com.apple.SpringBoard = {{\n\tstate = running\n\tpid = {}\n}}\n",
                state.spring_board_pid
            )),
            _ => exited(64, "", "unexpected"),
        })
    })
}

/// The `simctl spawn` commands, without their udid.
fn guest_commands(executor: &ScriptedExecutor) -> Vec<Vec<String>> {
    executor
        .arguments()
        .into_iter()
        .filter(|arguments| arguments.starts_with(&words(&["simctl", "spawn"])) && arguments.len() > 3)
        .map(|arguments| arguments[3..].to_vec())
        .collect()
}

fn writes(executor: &ScriptedExecutor) -> Vec<Vec<String>> {
    guest_commands(executor)
        .into_iter()
        .filter(|command| command[0] == "defaults" && command.iter().any(|word| word == "write"))
        .collect()
}

fn touched(executor: &ScriptedExecutor, word: &str) -> bool {
    guest_commands(executor).iter().any(|command| command.iter().any(|w| w == word))
}

/// The status bar in memory: every override and clear, in order.
#[derive(Default)]
struct RecordingStatusBar(Mutex<Vec<String>>);

impl RecordingStatusBar {
    fn events(&self) -> Vec<String> {
        self.0.lock().unwrap().clone()
    }
}

#[async_trait]
impl IosSimulatorStatusBarOverriding for RecordingStatusBar {
    async fn override_time(&self, text: &str, _: &str) -> TrailResult<()> {
        self.0.lock().unwrap().push(text.to_owned());
        Ok(())
    }

    async fn clear_time(&self, _: &str) -> TrailResult<()> {
        self.0.lock().unwrap().push("clear".to_owned());
        Ok(())
    }
}

struct Fixture {
    data: TempDir,
    session: Session,
    status_bar: Arc<RecordingStatusBar>,
    clock: IosSimulatorStatusBarClock,
}

impl Fixture {
    async fn open() -> Self {
        let data = TempDir::new().unwrap();
        let status_bar = Arc::new(RecordingStatusBar::default());
        let clock = IosSimulatorStatusBarClock::with_dependencies(
            data.path(),
            status_bar.clone(),
            Arc::new(SystemTime::now),
            chrono_tz::GMT,
        );
        Self { data, session: Session::open(UDID).await, status_bar, clock }
    }

    fn device_id(&self) -> &DeviceId {
        &self.session.device_id
    }

    fn toolbox(&self, executor: Arc<ScriptedExecutor>) -> TrailToolbox {
        let mut provider =
            IosSimulatorToolsProvider::new(configuration(self.data.path(), "/usr/bin/xcrun-regional-test"), executor);
        provider.status_bar_clock = self.clock.clone();
        toolbox(provider)
    }

    async fn apply(&self, toolbox: &TrailToolbox, changes: RegionalChanges) -> TrailResult<Applied> {
        let result = toolbox.apply_regional_changes(&changes, Vec::new(), &self.session.access()).await?;
        Ok(result)
    }
}

type Applied = trail_tools::RegionalMutationResult;

fn changes() -> RegionalChanges {
    RegionalChanges::default()
}

#[tokio::test]
async fn reads_languages_and_region_from_the_global_domain_and_the_zone_from_launchd() {
    let fixture = Fixture::open().await;
    let executor = guest(Some(&["pt-BR", "en-US"]), Some("pt_PT"), Some("Asia/Tokyo"), false);
    let toolbox = fixture.toolbox(executor.clone());

    let settings = toolbox.regional_settings(&fixture.session.access()).await.unwrap().settings;

    assert_eq!(settings.languages, ["pt-BR", "en-US"]);
    assert_eq!(settings.region.as_deref(), Some("PT"));
    assert_eq!(settings.time_zone, RegionalTimeZone::Identifier("Asia/Tokyo".to_owned()));
    assert_eq!(settings.effective_time_zone, "Asia/Tokyo");
    assert_eq!(settings.clock, RegionalClock::AUTOMATIC);
    assert_eq!(settings.capabilities.time_modes, [RegionalTimeMode::Automatic, RegionalTimeMode::StatusBar]);
    assert!(guest_commands(&executor).contains(&words(&["defaults", "export", "-g", "-"])));
    assert!(guest_commands(&executor).contains(&words(&["launchctl", "getenv", "TZ"])));
}

#[tokio::test]
async fn no_zone_follows_the_mac_and_no_languages_reads_as_english() {
    let fixture = Fixture::open().await;
    let toolbox = fixture.toolbox(guest(None, None, None, false));

    let settings = toolbox.regional_settings(&fixture.session.access()).await.unwrap().settings;

    assert_eq!(settings.languages, ["en"]);
    assert_eq!(settings.region, None);
    assert_eq!(settings.time_zone, RegionalTimeZone::Automatic);
    assert_eq!(settings.effective_time_zone, iana_time_zone::get_timezone().unwrap());
}

#[tokio::test]
async fn language_and_zone_are_written_and_spring_board_restarts_once() {
    let fixture = Fixture::open().await;
    let executor = guest(Some(&["en-US"]), Some("en_US"), None, false);
    let toolbox = fixture.toolbox(executor.clone());

    let result = fixture
        .apply(
            &toolbox,
            RegionalChanges {
                languages: Some(words(&["pt-BR", "en-US"])),
                time_zone: Some(RegionalTimeZone::Identifier("America/Sao_Paulo".to_owned())),
                ..changes()
            },
        )
        .await
        .unwrap();

    assert_eq!(
        writes(&executor),
        [
            words(&["defaults", "write", "-g", "AppleLanguages", "-array", "pt-BR", "en-US"]),
            words(&["defaults", "write", "-g", "AppleLocale", "-string", "pt_US"]),
        ]
    );
    assert!(guest_commands(&executor).contains(&words(&["launchctl", "setenv", "TZ", "America/Sao_Paulo"])));
    assert_eq!(
        guest_commands(&executor).into_iter().filter(|c| c.iter().any(|w| w == "kickstart")).collect::<Vec<_>>(),
        [words(&["launchctl", "kickstart", "-k", "system/com.apple.SpringBoard"])]
    );
    assert!(result.receipt.restarted_home_screen);
    assert_eq!(result.receipt.relaunched_application_id, None);
    assert_eq!(result.settings.languages, ["pt-BR", "en-US"]);
    assert_eq!(result.settings.region.as_deref(), Some("US"));
    assert_eq!(result.settings.time_zone, RegionalTimeZone::Identifier("America/Sao_Paulo".to_owned()));
    let record = IosSimulatorTimeZoneFiles::new(fixture.data.path()).load(fixture.device_id());
    assert_eq!(
        record.unwrap(),
        Some(IosSimulatorTimeZoneRecord { time_zone: "America/Sao_Paulo".to_owned(), boot_identity: None })
    );
}

#[tokio::test]
async fn region_alone_rewrites_the_locale_and_automatic_unsets_the_zone() {
    let fixture = Fixture::open().await;
    let files = IosSimulatorTimeZoneFiles::new(fixture.data.path());
    files
        .save(
            &IosSimulatorTimeZoneRecord {
                time_zone: "Asia/Tokyo".to_owned(),
                boot_identity: Some("boot-1".to_owned()),
            },
            fixture.device_id(),
        )
        .unwrap();
    let executor = guest(Some(&["pt-BR"]), Some("pt_BR"), Some("Asia/Tokyo"), false);
    let toolbox = fixture.toolbox(executor.clone());

    let result = fixture
        .apply(
            &toolbox,
            RegionalChanges {
                region: Some("PT".to_owned()),
                time_zone: Some(RegionalTimeZone::Automatic),
                ..changes()
            },
        )
        .await
        .unwrap();

    assert_eq!(writes(&executor), [words(&["defaults", "write", "-g", "AppleLocale", "-string", "pt_PT"])]);
    assert!(guest_commands(&executor).contains(&words(&["launchctl", "unsetenv", "TZ"])));
    assert_eq!(result.settings.region.as_deref(), Some("PT"));
    assert_eq!(result.settings.time_zone, RegionalTimeZone::Automatic);
    assert_eq!(files.load(fixture.device_id()).unwrap(), None);
}

#[tokio::test]
async fn the_in_app_time_is_refused_before_the_device_is_touched() {
    let fixture = Fixture::open().await;
    let executor = guest(Some(&["en-US"]), Some("en_US"), None, false);
    let toolbox = fixture.toolbox(executor.clone());
    let clock = RegionalClock::new(RegionalTimeMode::Application, Some(SystemTime::now())).unwrap();

    let error = fixture.apply(&toolbox, RegionalChanges { clock: Some(clock), ..changes() }).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(!touched(&executor, "write") && !touched(&executor, "kickstart"));
    assert!(fixture.status_bar.events().is_empty());
}

#[tokio::test]
async fn a_status_bar_time_is_drawn_with_no_restart_and_keeps_moving() {
    let fixture = Fixture::open().await;
    let executor = guest(Some(&["en-US"]), Some("en_US"), Some("UTC"), false);
    let toolbox = fixture.toolbox(executor.clone());
    let clock = RegionalClock::new(RegionalTimeMode::StatusBar, Some(evening())).unwrap();

    let result = fixture.apply(&toolbox, RegionalChanges { clock: Some(clock), ..changes() }).await.unwrap();

    assert_eq!(fixture.status_bar.events(), ["2026-12-24T21:41:00.000Z"]);
    assert!(!touched(&executor, "kickstart"));
    assert!(!result.receipt.restarted_home_screen);
    assert_eq!(result.settings.clock.mode, RegionalTimeMode::StatusBar);
    let shown = result.settings.clock.custom_time.unwrap();
    assert!(shown.duration_since(evening()).unwrap() < Duration::from_secs(60));
    assert!(fixture.clock.is_ticking(fixture.device_id()));
}

#[tokio::test]
async fn back_to_the_macs_time_clears_the_bars_time_and_forgets_it() {
    let fixture = Fixture::open().await;
    fixture.clock.set(SystemTime::now(), "UTC", fixture.device_id(), 0).await.unwrap();
    let toolbox = fixture.toolbox(guest(Some(&["en-US"]), Some("en_US"), None, false));

    let result =
        fixture.apply(&toolbox, RegionalChanges { clock: Some(RegionalClock::AUTOMATIC), ..changes() }).await.unwrap();

    assert_eq!(fixture.status_bar.events().last().map(String::as_str), Some("clear"));
    assert_eq!(result.settings.clock, RegionalClock::AUTOMATIC);
    assert_eq!(fixture.clock.shown_time(fixture.device_id()), None);
    assert!(!fixture.clock.is_ticking(fixture.device_id()));
}

#[tokio::test]
async fn a_zone_change_draws_the_bar_time_again_before_spring_board_restarts() {
    let fixture = Fixture::open().await;
    fixture.clock.set(evening(), "UTC", fixture.device_id(), 0).await.unwrap();
    let executor = guest(Some(&["en-US"]), Some("en_US"), Some("UTC"), false);
    let toolbox = fixture.toolbox(executor.clone());
    let zone = RegionalTimeZone::Identifier("Asia/Tokyo".to_owned());

    fixture.apply(&toolbox, RegionalChanges { time_zone: Some(zone), ..changes() }).await.unwrap();

    assert!(touched(&executor, "kickstart"));
    // The clock runs on the Mac's own, so the second draw is at least at the minute first drawn.
    let events = fixture.status_bar.events();
    assert_eq!(events.len(), 2);
    assert_eq!(events[0], "2026-12-24T21:41:00.000Z");
    assert!(events[1].starts_with("2026-12-25T06:41:"), "{events:?}");
}

#[tokio::test]
async fn a_failed_write_stops_before_spring_board_restarts() {
    let fixture = Fixture::open().await;
    let executor = guest(Some(&["en-US"]), Some("en_US"), None, true);
    let toolbox = fixture.toolbox(executor.clone());

    let changes = RegionalChanges { languages: Some(words(&["fr-FR"])), ..changes() };
    let _: TrailError = fixture.apply(&toolbox, changes).await.unwrap_err();

    assert!(!touched(&executor, "kickstart"));
}

#[test]
fn unknown_device_languages_are_skipped_and_duplicates_folded() {
    let languages = ["pt-BR", "pt_BR", "x-klingon", "en"].map(plist::Value::from);
    let preferences: plist::Dictionary =
        [("AppleLanguages".to_owned(), plist::Value::Array(languages.to_vec()))].into_iter().collect();
    let (languages, region) = languages_and_region(&preferences);
    assert_eq!(languages, ["pt-BR", "en"]);
    assert_eq!(region.as_deref(), Some("BR"));
}
