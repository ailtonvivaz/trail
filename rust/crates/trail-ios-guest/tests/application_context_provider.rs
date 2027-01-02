#![cfg(target_os = "macos")]

use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use chrono::{Local, NaiveDateTime, TimeZone as _};
use trail_base::{Buffering, TrailErrorCode, TrailResult, event_stream, throwing_event_stream};
use trail_ios_guest::{
    FrontBoardEvent, FrontBoardForegroundProcess, FrontBoardLineParser, FrontBoardRunningApplications,
    IosSimulatorApplicationContextOptions, IosSimulatorApplicationContextProvider, IosSimulatorLogStream,
    IosSimulatorLogStreamLaunching, IosSimulatorProcessIdentity,
};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};
use trail_runtime::ApplicationSurface;

fn line(bundle_id: &str, pid: i64, field: &str, value: &str) -> String {
    format!(
        "2026-07-26 10:50:18.173 Df SpringBoard[94243:2273d8c] [com.apple.FrontBoard:Process] \
         [app<{bundle_id}>:{pid}] Setting process {field} to: {value}"
    )
}

fn visibility(bundle_id: &str, pid: i64, value: &str) -> String {
    line(bundle_id, pid, "visibility", value)
}

fn workspace_line(bundle_id: &str, pid: i64, from: &str, to: &str) -> String {
    format!(
        "2026-10-27 21:03:52.786 Df SpringBoard[47819:3125c9] [com.apple.FrontBoard:ProcessWorkspace] \
         [app<{bundle_id}>:{pid}] Workspace state did change: {from} --> {to} (assertion acquired)."
    )
}

fn focus_line(from: &str, from_scene: &str, to: &str, to_scene: &str) -> String {
    let token = "com.apple.frontboard.systemappservices/FBSceneManager:sceneID%3A";
    format!(
        "2026-10-28 11:32:49.706 Df SpringBoard[12346:7263] [com.apple.SpringBoard:KeyboardFocus] \
         [coordinator] appSceneTokenWithFocus {token}{from}-{from_scene} -> {token}{to}-{to_scene}"
    )
}

fn app(identifier: &str) -> ApplicationSurface {
    ApplicationSurface::Application(identifier.to_owned())
}

#[test]
fn parser_accepts_measured_front_board_transitions() {
    let owned = str::to_owned;
    assert_eq!(
        FrontBoardLineParser::event(&visibility("com.apple.mobilecal", 94_888, "Foreground")),
        Some(FrontBoardEvent::Foreground(owned("com.apple.mobilecal")))
    );
    assert_eq!(
        FrontBoardLineParser::event(&visibility("com.apple.Preferences", 53_814, "Background")),
        Some(FrontBoardEvent::Background(owned("com.apple.Preferences")))
    );
    assert_eq!(
        FrontBoardLineParser::event(&line("com.apple.Preferences", 43_452, "task state", "Not Running")),
        Some(FrontBoardEvent::Terminated(owned("com.apple.Preferences")))
    );
    // Measured on iOS 27.2 (iPhone Duo): a cold launch sets visibility before the pid exists.
    assert_eq!(
        FrontBoardLineParser::event(&visibility("com.apple.Preferences", -1, "Foreground")),
        Some(FrontBoardEvent::Foreground(owned("com.apple.Preferences")))
    );
}

#[test]
fn only_spring_boards_front_board_workspace_drives_the_foreground_surface() {
    for part in [
        "process == \"SpringBoard\"",
        "subsystem == \"com.apple.FrontBoard\"",
        "category == \"Process\"",
        "category == \"ProcessWorkspace\"",
    ] {
        assert!(FrontBoardLineParser::LOG_PREDICATE.contains(part), "{part}");
    }
}

#[test]
fn a_workspace_leaving_the_screen_clears_an_app_whose_background_was_never_logged() {
    let sample = "com.trail.sample.nativeios";
    let foreground = visibility(sample, 45_646, "Foreground");
    let prewarm = workspace_line(sample, 45_646, "XX-None[0]", "BG-Active[40]");
    assert_eq!(FrontBoardLineParser::event(&prewarm), Some(FrontBoardEvent::Background(sample.to_owned())));
    assert_eq!(FrontBoardLineParser::replay(&[&foreground, &prewarm]), ApplicationSurface::Home);
    // Staying on the screen is not a background.
    let focal = workspace_line(sample, 45_646, "FV-Focal[100]", "FV-Focal[101]");
    assert_eq!(FrontBoardLineParser::event(&focal), Some(FrontBoardEvent::OnScreen(sample.to_owned(), 101)));
    assert_eq!(FrontBoardLineParser::replay(&[&foreground, &focal]), app(sample));
}

#[test]
fn a_split_screen_shows_both_apps_and_focus_follows_the_keyboard_focus() {
    let sample = "com.trail.sample.nativeios";
    let safari = "com.apple.mobilesafari";
    let sample_scene = "BA7BDA2A-DD00-4F38-84C8-819F3E56B28D";
    let safari_scene = "B659FC7E-BFEB-458D-B9B9-7ADE0EC199C6";
    let mut lines = vec![
        workspace_line(sample, 17_372, "XX-None[0]", "FV-Focal[100]"),
        workspace_line(sample, 17_372, "FV-Focal[100]", "FV-Focal[101]"),
        workspace_line(safari, 19_295, "XX-None[0]", "FV-Focal[100]"),
        visibility(safari, 19_295, "Foreground"),
        workspace_line(sample, 17_372, "FV-Focal[101]", "FV-Focal[100]"),
        workspace_line(safari, 19_295, "FV-Focal[100]", "FV-Focal[101]"),
    ];
    let top = |lines: &[String]| FrontBoardLineParser::replay_visible(lines).unwrap().top();
    let on_screen = |lines: &[String]| FrontBoardLineParser::replay_visible(lines).unwrap().on_screen();
    assert_eq!(top(&lines).as_deref(), Some(safari));
    assert_eq!(on_screen(&lines), [safari, sample]);
    let split = lines.clone();

    // A touch on the sample's side.
    let touch = focus_line(safari, safari_scene, sample, sample_scene);
    assert_eq!(FrontBoardLineParser::event(&touch), Some(FrontBoardEvent::Focus(format!("{sample}-{sample_scene}"))));
    lines.push(touch);
    assert_eq!(top(&lines).as_deref(), Some(sample));
    assert_eq!(on_screen(&lines), [sample, safari]);
    // Performance samples the same app the context reports, with its process.
    assert_eq!(
        FrontBoardLineParser::foreground_process(&lines),
        Some(FrontBoardForegroundProcess { application_id: sample.to_owned(), process_id: 17_372 })
    );

    // And back on Safari's.
    lines.push(focus_line(sample, sample_scene, safari, safari_scene));
    assert_eq!(top(&lines).as_deref(), Some(safari));

    // Safari leaves (`FG-Active` on its way out): the sample is alone on screen.
    lines.push(workspace_line(safari, 19_295, "FV-Focal[101]", "FG-Active[90]"));
    lines.push(workspace_line(sample, 17_372, "FV-Focal[100]", "FV-Focal[101]"));
    assert_eq!(on_screen(&lines), [sample]);

    // A production app names its scene `<bundle>-default`, not `<bundle>-<UUID>` (measured).
    let example = "com.example.SampleApp.beta";
    let mut with_example = split;
    with_example.extend([
        workspace_line(safari, 19_295, "FV-Focal[101]", "FG-Active[90]"),
        workspace_line(example, 42_323, "XX-None[0]", "FV-Focal[100]"),
        workspace_line(example, 42_323, "FV-Focal[100]", "FV-Focal[101]"),
        focus_line(example, "default", sample, sample_scene),
    ]);
    assert_eq!(top(&with_example).as_deref(), Some(sample));
    with_example.push(focus_line(sample, sample_scene, example, "default"));
    assert_eq!(top(&with_example).as_deref(), Some(example));

    // The keyboard's own workspace is not an app beside the user's.
    let keyboard = workspace_line("com.apple.InputUI", 1, "XX-None[0]", "FV-Focal[100]");
    assert_eq!(FrontBoardLineParser::event(&keyboard), None);
}

#[test]
fn app_library_in_front_means_no_app_is() {
    let library = "com.apple.DocumentManager.DockFolderViewService";
    let foreground = visibility("com.trail.sample.nativeios", 45_646, "Foreground");
    let library_foreground = visibility(library, 49_437, "Foreground");
    let library_background = visibility(library, 49_437, "Background");
    assert_eq!(FrontBoardLineParser::event(&library_foreground), Some(FrontBoardEvent::Home));
    assert_eq!(FrontBoardLineParser::event(&library_background), None);
    assert_eq!(FrontBoardLineParser::replay(&[&foreground, &library_foreground]), ApplicationSurface::Home);
    assert_eq!(
        FrontBoardLineParser::replay(&[&foreground, &library_foreground, &library_background]),
        ApplicationSurface::Home
    );
}

#[test]
fn replay_keeps_the_latest_top_app_and_distinguishes_unknown_from_home() {
    let preferences = visibility("com.apple.Preferences", 53_814, "Foreground");
    let calendar = visibility("com.apple.mobilecal", 94_888, "Foreground");
    assert_eq!(FrontBoardLineParser::replay(&[&preferences, &calendar]), app("com.apple.mobilecal"));
    let background = visibility("com.apple.Preferences", 53_814, "Background");
    assert_eq!(FrontBoardLineParser::replay(&[&preferences, &background]), ApplicationSurface::Home);
    assert_eq!(FrontBoardLineParser::replay(&["unrelated log line"]), ApplicationSurface::Unknown);
}

#[test]
fn a_system_prompt_over_the_app_falls_back_to_the_app() {
    let sample = "com.trail.sample.nativeios";
    let prompt = "com.apple.ContactsUI.LimitedAccessPromptView";
    let mut lines = vec![
        visibility(sample, 69_977, "Foreground"),
        visibility("com.example.SampleApp", 67_724, "Background"),
        visibility(prompt, -1, "Background"),
        visibility(prompt, -1, "Foreground"),
        visibility(prompt, 85_909, "Background"),
    ];
    assert_eq!(FrontBoardLineParser::replay(&lines), app(sample));
    lines.push(visibility(sample, 69_977, "Background"));
    assert_eq!(FrontBoardLineParser::replay(&lines), ApplicationSurface::Home);
}

#[test]
fn widget_renderer_processes_never_become_the_foreground_app() {
    let widget = visibility("com.apple.chrono.WidgetRenderer-Default", 94_462, "Foreground");
    assert_eq!(FrontBoardLineParser::event(&widget), None);
}

#[test]
fn the_run_record_follows_front_board() {
    let example = "com.example.SampleApp";
    let safari = "com.apple.mobilesafari";
    let lines = [
        visibility(example, 55_569, "Foreground"),
        visibility(example, 55_569, "Background"),
        visibility(safari, 55_600, "Foreground"),
        line(example, 55_569, "task state", "Not Running"),
    ];
    let covered = FrontBoardRunningApplications::replay(&lines, true);
    let state = covered.state().unwrap();
    assert_eq!(state.is_running(example), Some(false));
    assert_eq!(state.is_running(safari), Some(true));
    assert_eq!(state.is_running("com.never.seen"), Some(false));
    let partial = FrontBoardRunningApplications::replay(&lines, false);
    assert_eq!(partial.state().unwrap().is_running("com.never.seen"), None);
    // A relaunch seen live wins over the history's end.
    let mut live = FrontBoardRunningApplications::default();
    live.apply(&FrontBoardEvent::Foreground(example.to_owned()));
    assert_eq!(covered.overridden(&live).state().unwrap().is_running(example), Some(true));
    assert!(IosSimulatorApplicationContextProvider::history_covers_boot(Some(600)));
    assert!(!IosSimulatorApplicationContextProvider::history_covers_boot(Some(86_400)));
    assert!(!IosSimulatorApplicationContextProvider::history_covers_boot(None));
}

#[test]
fn history_is_read_from_the_boot_on_at_most_two_hours() {
    let window = IosSimulatorApplicationContextProvider::history_window;
    assert_eq!(window(Some(30)), "2m");
    assert_eq!(window(Some(600)), "12m");
    assert_eq!(window(Some(86_400)), "120m");
    assert_eq!(window(None), "120m");
}

type Hook = Box<dyn FnOnce() + Send>;

/// Answers `log show` with fixed history, running the hook first to stage a live transition.
struct ReconcileExecutor {
    output: String,
    hook: Mutex<Option<Hook>>,
}

#[async_trait]
impl SimulatorCommandExecuting for ReconcileExecutor {
    async fn run(&self, _: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        let hook = self.hook.lock().unwrap().take();
        if let Some(hook) = hook {
            hook();
        }
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(0),
            standard_output: self.output.clone(),
            standard_error: String::new(),
        })
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("reconcile uses only finite Simulator commands")
    }
}

fn provider(history: String) -> (IosSimulatorApplicationContextProvider, Arc<ReconcileExecutor>) {
    let executor = Arc::new(ReconcileExecutor { output: history, hook: Mutex::default() });
    let options = IosSimulatorApplicationContextOptions {
        command_executor: executor.clone(),
        seconds_since_boot: Some(Arc::new(|| None)),
        ..Default::default()
    };
    (IosSimulatorApplicationContextProvider::new("sim", options), executor)
}

#[tokio::test]
async fn a_reconcile_that_raced_a_live_transition_keeps_the_live_surface() {
    let settings = "com.apple.Preferences";
    let (provider, executor) = provider(visibility("com.trail.sample.nativeios", 934, "Foreground"));
    let (sender, _stream) = event_stream(Buffering::Unbounded);
    // Settings comes to the front while `log show` is still reading the older history.
    let live = provider.clone();
    *executor.hook.lock().unwrap() =
        Some(Box::new(move || live.consume(&visibility(settings, 93_797, "Foreground"), &sender)));

    let observation = provider.reconcile().await.unwrap();

    assert_eq!(observation.surface, app(settings));
}

#[tokio::test]
async fn reconcile_seeds_the_live_stack_with_apps_opened_before() {
    let sample = "com.trail.sample.nativeios";
    let prompt = "com.apple.ContactsUI.LimitedAccessPromptView";
    let (provider, _) = provider(visibility(sample, 934, "Foreground"));
    let (sender, mut stream) = event_stream(Buffering::Unbounded);

    assert_eq!(provider.reconcile().await.unwrap().surface, app(sample));
    provider.consume(&visibility(prompt, 85_909, "Foreground"), &sender);
    provider.consume(&visibility(prompt, 85_909, "Background"), &sender);
    sender.finish();

    let mut surfaces = Vec::new();
    while let Some(observation) = stream.next().await {
        surfaces.push(observation.unwrap().surface);
    }
    assert_eq!(surfaces, [app(prompt), app(sample)]);
}

/// A `log stream` that prints these lines and goes on running.
struct PrintedLines(Vec<String>);

impl IosSimulatorLogStreamLaunching for PrintedLines {
    fn launch(&self, _: SimulatorCommand) -> IosSimulatorLogStream {
        let (sender, lines) = throwing_event_stream(Buffering::Unbounded);
        for line in &self.0 {
            sender.send(line.clone());
        }
        IosSimulatorLogStream::new(lines, move || sender.finish())
    }
}

#[tokio::test]
async fn an_observation_that_lost_lines_ends_so_the_history_is_read() {
    let options = IosSimulatorApplicationContextOptions {
        log_streams: Arc::new(PrintedLines(vec![
            visibility("com.example.app", 934, "Foreground"),
            "=== Messages dropped during live streaming (use `log show` to see what they were)".to_owned(),
            visibility("com.apple.Preferences", 935, "Foreground"),
        ])),
        ..Default::default()
    };
    let provider = IosSimulatorApplicationContextProvider::new("sim", options);
    let mut stream = provider.observe().unwrap();

    assert_eq!(stream.next().await.unwrap().unwrap().surface, app("com.example.app"));
    let error = stream.next().await.unwrap().unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(stream.next().await.is_none());
}

fn date(text: &str) -> SystemTime {
    let naive = NaiveDateTime::parse_from_str(text, "%Y-%m-%d %H:%M:%S%.3f").unwrap();
    SystemTime::from(Local.from_local_datetime(&naive).earliest().unwrap())
}

fn stamped(time: &str, text: &str) -> String {
    format!("{time} Df SpringBoard[1:1] {text}")
}

#[test]
fn lines_from_before_the_boot_are_dropped() {
    let old = stamped("2026-07-26 10:49:03.000", "old");
    let fresh = stamped("2026-07-26 10:49:50.000", "fresh");
    let kept = IosSimulatorApplicationContextProvider::lines_since_boot(
        vec![old, fresh.clone()],
        Some(20),
        date("2026-07-26 10:50:00.000"),
    );
    assert_eq!(kept, [fresh]);
}

#[test]
fn a_live_line_is_from_when_the_guest_wrote_it() {
    let written_at = |line: &str, wall_now| IosSimulatorApplicationContextProvider::written_at(line, wall_now, 5_000);
    let line = stamped("2026-10-27 21:03:52.786", "Setting process visibility to: Foreground");
    let wrote = date("2026-10-27 21:03:52.786");
    assert_eq!(written_at(&line, wrote + Duration::from_nanos(2_000)), 3_000);
    // Longer ago than the clock counts, a wall clock set back, and a line without a time.
    assert_eq!(written_at(&line, wrote + Duration::from_secs(1)), 0);
    assert_eq!(written_at(&line, wrote - Duration::from_secs(1)), 5_000);
    assert_eq!(written_at("continued", wrote), 5_000);
}

#[test]
fn a_line_without_a_timestamp_follows_the_entry_before_it() {
    let lines = vec![
        stamped("2026-07-26 10:49:03.000", "old"),
        "  continuation of old".to_owned(),
        stamped("2026-07-26 10:49:50.000", "fresh"),
        "  continuation of fresh".to_owned(),
    ];
    let kept = IosSimulatorApplicationContextProvider::lines_since_boot(
        lines.clone(),
        Some(20),
        date("2026-07-26 10:50:00.000"),
    );
    assert_eq!(kept, lines[2..]);
}

#[test]
fn unreadable_timestamps_and_an_unknown_boot_keep_everything() {
    let now = date("2026-07-26 10:50:00.000");
    let junk = vec!["Timestamp Ty Process", "not-a-date 12:00 text"];
    assert_eq!(IosSimulatorApplicationContextProvider::lines_since_boot(junk.clone(), Some(20), now), junk);
    let old = vec![stamped("2026-07-26 10:49:03.000", "old")];
    assert_eq!(IosSimulatorApplicationContextProvider::lines_since_boot(old.clone(), None, now), old);
    let foreground = visibility("com.example.app", 1, "Foreground");
    let since = IosSimulatorApplicationContextProvider::lines_since_boot(vec![foreground], Some(5), SystemTime::now());
    assert_eq!(FrontBoardLineParser::replay(&since), ApplicationSurface::Unknown);
}

#[test]
fn only_an_app_bundle_tagged_hidden_is_a_view_service() {
    for (tags, expected) in [(vec!["hidden"], true), (vec!["watch-companion"], false), (vec![], false)] {
        let mut info = plist::Dictionary::new();
        info.insert(
            "SBAppTags".to_owned(),
            plist::Value::Array(tags.iter().map(|tag| plist::Value::String((*tag).to_owned())).collect()),
        );
        assert_eq!(IosSimulatorProcessIdentity::is_view_service_info(&info), expected, "{tags:?}");
    }
}

#[test]
fn only_an_apps_main_binary_names_an_application() {
    let bundle = IosSimulatorProcessIdentity::application_bundle_path_of_executable;
    let app =
        "/Users/dev/Library/Developer/CoreSimulator/Devices/D/data/Containers/Bundle/Application/A/ExampleApp.app";
    assert_eq!(bundle(&format!("{app}/ExampleApp")).as_deref(), Some(app));
    assert_eq!(
        bundle("/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app/SpringBoard").as_deref(),
        Some("/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app")
    );
    let web_content = "/R/RuntimeRoot/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/com.apple.WebKit.WebContent";
    assert_eq!(bundle(web_content), None);
    assert_eq!(bundle(&format!("/Applications/Xcode.app/Contents/Developer{web_content}")), None);
}
