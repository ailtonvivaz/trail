//! Which application is in front: ActivityManager's events and the activity stack.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::{
    AndroidActivityManagerEvent, AndroidActivityManagerLineParser, AndroidApplicationContextEventStream,
    AndroidApplicationContextEventStreamOpening, AndroidApplicationContextProvider,
};
use trail_application::ApplicationContextObservationStream;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, TrailErrorCode, throwing_event_stream};
use trail_runtime::{
    ApplicationContextFields, ApplicationContextObservation, ApplicationPresence, ApplicationPresenceOrigin,
    ApplicationPresenceReducer, ApplicationSurface,
};

const SETTINGS_START: &str =
    "I/ActivityTaskManager(  504): START u0 {flg=0x10000000 cmp=com.android.settings/.Settings} from uid 2000";
const SETTINGS_DISPLAYED: &str = "I/ActivityTaskManager(  504): Displayed com.android.settings/.Settings: +1s519ms";
const HOME_START: &str = "I/ActivityTaskManager(  504): START u0 {act=android.intent.action.MAIN cat=[android.intent.category.HOME] flg=0x10000100 cmp=com.google.android.apps.nexuslauncher/.NexusLauncherActivity} from uid 0";
const SETTINGS_KILLED: &str = "I/ActivityManager(  504): Killing 27030:com.android.settings/1000 (adj 700): stop com.android.settings due to from pid 27372";
const SETTINGS_DIED: &str = "W/ActivityTaskManager(  504): Force removing ActivityRecord{a2078a1 u0 com.android.settings/.Settings} t298 f}}: app died";
const PERMISSION_DIALOG: &str = "I/ActivityTaskManager(  504): START u0 {cmp=com.google.android.permissioncontroller/androidx.activity.ComponentActivity} from uid 10123";

const SETTINGS: &str = "com.android.settings";
const PERMISSION_CONTROLLER: &str = "com.google.android.permissioncontroller";
const LAUNCHER_RESOLUTION: &str = "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n";
const LAUNCHER_DUMP: &str = "ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)\n  topResumedActivity=ActivityRecord{11aa u0 com.google.android.apps.nexuslauncher/.NexusLauncherActivity} t2}";
const SETTINGS_DUMP: &str = "ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)\n  topResumedActivity=ActivityRecord{881b55b u0 com.android.settings/.Settings} t33}";

fn application(id: &str) -> ApplicationSurface {
    ApplicationSurface::Application(id.to_owned())
}

fn system_ui(owner: &str) -> ApplicationSurface {
    ApplicationSurface::SystemUi { owner: Some(owner.to_owned()) }
}

/// Answers `am get-current-user` itself and keeps it out of the observed commands.
struct Executor {
    results: Mutex<VecDeque<String>>,
    commands: Mutex<Vec<AndroidCommand>>,
    current_user: &'static str,
}

impl Executor {
    fn new<S: Into<String>>(results: impl IntoIterator<Item = S>, current_user: &'static str) -> Arc<Self> {
        Arc::new(Self {
            results: Mutex::new(results.into_iter().map(Into::into).collect()),
            commands: Mutex::new(Vec::new()),
            current_user,
        })
    }

    fn arguments(&self) -> Vec<Vec<String>> {
        self.commands.lock().unwrap().iter().map(|command| command.arguments.clone()).collect()
    }
}

fn success(output: impl Into<String>) -> CommandResult {
    CommandResult {
        termination: CommandTermination::Exited(0),
        standard_output: output.into(),
        standard_error: String::new(),
    }
}

impl CommandRunner for Executor {
    async fn run(&self, command: AndroidCommand, _timeout: Duration) -> Result<CommandResult, CommandError> {
        if command.arguments.ends_with(&["am".to_owned(), "get-current-user".to_owned()]) {
            return Ok(success(self.current_user));
        }
        let arguments = command.arguments.clone();
        self.commands.lock().unwrap().push(command);
        let result = self.results.lock().unwrap().pop_front();
        Ok(success(result.unwrap_or_else(|| panic!("Unexpected command: {arguments:?}"))))
    }
}

/// Plays a fixed set of lines. It ends the stream after them unless `open_ended`.
struct Opener {
    lines: Vec<&'static str>,
    open_ended: bool,
    command: Mutex<Option<AndroidCommand>>,
    terminated: Arc<AtomicBool>,
}

impl Opener {
    fn new(lines: impl IntoIterator<Item = &'static str>) -> Arc<Self> {
        Self::make(lines.into_iter().collect(), false)
    }

    fn never_ending() -> Arc<Self> {
        Self::make(Vec::new(), true)
    }

    fn make(lines: Vec<&'static str>, open_ended: bool) -> Arc<Self> {
        Arc::new(Self { lines, open_ended, command: Mutex::new(None), terminated: Arc::new(AtomicBool::new(false)) })
    }
}

impl AndroidApplicationContextEventStreamOpening for Opener {
    fn open(&self, command: AndroidCommand) -> AndroidApplicationContextEventStream {
        *self.command.lock().unwrap() = Some(command);
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        let terminated = Arc::clone(&self.terminated);
        sender.on_termination(move |_| terminated.store(true, Ordering::SeqCst));
        for line in &self.lines {
            sender.send((*line).to_owned());
        }
        if !self.open_ended {
            sender.finish();
        }
        AndroidApplicationContextEventStream::new(stream, move || sender.finish())
    }
}

fn provider(
    serial: &str,
    adb: &str,
    executor: &Arc<Executor>,
    opener: &Arc<Opener>,
    now: u64,
    generation: u64,
) -> AndroidApplicationContextProvider {
    AndroidApplicationContextProvider::with_sources(
        serial,
        PathBuf::from(adb),
        executor.clone(),
        opener.clone(),
        Arc::new(FakeRuntimeClock::new(now)),
        generation,
    )
}

fn idle_executor() -> Arc<Executor> {
    Executor::new(Vec::<String>::new(), "0\n")
}

async fn next(stream: &mut ApplicationContextObservationStream) -> ApplicationContextObservation {
    tokio::time::timeout(Duration::from_secs(10), stream.next()).await.unwrap().unwrap().unwrap()
}

fn is_running(observation: &ApplicationContextObservation, id: &str) -> Option<bool> {
    observation.run_state.as_ref().and_then(|state| state.is_running(id))
}

#[test]
fn parses_real_activity_manager_event_forms() {
    use AndroidActivityManagerEvent as Event;
    let event = AndroidActivityManagerLineParser::event;

    assert_eq!(event(SETTINGS_START), Some(Event::Foreground(SETTINGS.to_owned())));
    assert_eq!(event(SETTINGS_DISPLAYED), Some(Event::Foreground(SETTINGS.to_owned())));
    assert_eq!(event(HOME_START), Some(Event::Home));
    assert_eq!(event(SETTINGS_KILLED), Some(Event::Exited(SETTINGS.to_owned())));
    assert_eq!(event(SETTINGS_DIED), Some(Event::Exited(SETTINGS.to_owned())));
    assert_eq!(event(PERMISSION_DIALOG), Some(Event::SystemUi(PERMISSION_CONTROLLER.to_owned())));
    assert_eq!(
        event("I/ActivityManager( 504): Start proc 123:com.example/u0a123 for service"),
        Some(Event::Started("com.example".to_owned()))
    );
    assert_eq!(
        event("I/ActivityManager( 504): Start proc 124:com.example:remote/u0a123 for service"),
        Some(Event::Started("com.example".to_owned()))
    );
}

#[test]
fn replay_preserves_arrival_order_and_does_not_infer_home_after_an_exit() {
    let replay = |lines: &[&str]| AndroidActivityManagerLineParser::replay(lines.iter().copied());

    assert_eq!(replay(&[SETTINGS_START, SETTINGS_DISPLAYED, HOME_START]), ApplicationSurface::Home);
    assert_eq!(replay(&[SETTINGS_START, SETTINGS_KILLED]), ApplicationSurface::Unknown);
    assert_eq!(
        replay(&["I/ActivityTaskManager(  504): START u0 {cmp=com.example/.Main} from uid 2000", SETTINGS_KILLED]),
        application("com.example")
    );
    assert_eq!(replay(&[SETTINGS_START, PERMISSION_DIALOG]), system_ui(PERMISSION_CONTROLLER));
    assert_eq!(replay(&["noise"]), ApplicationSurface::Unknown);
}

#[test]
fn dumpsys_distinguishes_application_system_ui_home_and_unknown() {
    let surface = AndroidActivityManagerLineParser::dumpsys_surface;

    assert_eq!(surface(""), ApplicationSurface::Unknown);
    assert_eq!(surface("ACTIVITY MANAGER ACTIVITIES\n  no resumed activity"), ApplicationSurface::Home);
    assert_eq!(
        surface("topResumedActivity=ActivityRecord{881b55b u0 com.example/.MainActivity} t33}"),
        application("com.example")
    );
    assert_eq!(
        surface("mResumedActivity: ActivityRecord{bb21 u10 com.android.systemui/.recents.RecentsActivity} t4}"),
        system_ui("com.android.systemui")
    );
}

#[test]
fn the_launcher_parser_selects_the_final_resolved_component() {
    let launcher = AndroidActivityManagerLineParser::launcher_application_id;

    assert_eq!(
        launcher("priority=0\ncom.google.android.apps.nexuslauncher/.NexusLauncherActivity\n").as_deref(),
        Some("com.google.android.apps.nexuslauncher")
    );
    assert_eq!(launcher("No activity found\n"), None);
}

#[tokio::test]
async fn home_is_resolved_for_the_devices_current_user() {
    let executor = Executor::new([LAUNCHER_DUMP, LAUNCHER_RESOLUTION], "150\n");
    let provider = provider("TESTSERIAL01", "/sdk/platform-tools/adb", &executor, &Opener::new([]), 42, 7);

    provider.reconcile().await.unwrap();

    assert_eq!(
        executor.arguments()[1],
        [
            "-s",
            "TESTSERIAL01",
            "shell",
            "cmd",
            "package",
            "resolve-activity",
            "--user",
            "150",
            "--brief",
            "-a",
            "android.intent.action.MAIN",
            "-c",
            "android.intent.category.HOME",
        ]
    );
}

#[tokio::test]
async fn reconcile_uses_dumpsys_resolves_home_once_and_advances_the_generation_sequence() {
    let executor = Executor::new([LAUNCHER_DUMP, LAUNCHER_RESOLUTION, SETTINGS_DUMP], "0\n");
    let provider = provider("emulator-5554", "/sdk/platform-tools/adb", &executor, &Opener::new([]), 42, 7);

    let first = provider.reconcile().await.unwrap();
    let second = provider.reconcile().await.unwrap();

    assert_eq!(first.surface, ApplicationSurface::Home);
    assert_eq!(first.generation, 7);
    assert_eq!(first.sequence, 1);
    assert_eq!(first.observed_at_monotonic_nanoseconds, 42);
    assert_eq!(second.surface, application(SETTINGS));
    assert_eq!(second.sequence, 2);
    let script = AndroidApplicationContextProvider::reconcile_script();
    let reconcile = vec!["-s", "emulator-5554", "shell", script.as_str()];
    assert_eq!(
        executor.arguments(),
        [
            reconcile.clone(),
            vec![
                "-s",
                "emulator-5554",
                "shell",
                "cmd",
                "package",
                "resolve-activity",
                "--user",
                "0",
                "--brief",
                "-a",
                "android.intent.action.MAIN",
                "-c",
                "android.intent.category.HOME",
            ],
            reconcile,
        ]
    );
}

#[tokio::test]
async fn reconcile_reads_the_process_list_and_an_app_absent_from_it_does_not_run() {
    let dump =
        format!("{LAUNCHER_DUMP}--trail-process-list--\n\ninit\n[kworker/0:2]\ncom.example\ncom.example:remote\n");
    let executor = Executor::new([dump, LAUNCHER_RESOLUTION.to_owned()], "0\n");
    let provider = provider("emulator-5554", "adb", &executor, &Opener::new([]), 42, 7);

    let observation = provider.reconcile().await.unwrap();

    assert_eq!(observation.surface, ApplicationSurface::Home);
    assert!(observation.run_state.as_ref().is_some_and(|state| state.complete));
    assert_eq!(is_running(&observation, "com.example"), Some(true));
    assert_eq!(is_running(&observation, SETTINGS), Some(false));
    let in_front = ApplicationContextObservation::new(ApplicationContextFields {
        surface: application(SETTINGS),
        visible_application_ids: None,
        evidence: None,
        run_state: None,
        home_application_id: None,
        generation: 6,
        sequence: 1,
        observed_at_monotonic_nanoseconds: 1,
    })
    .unwrap();
    let previous = ApplicationPresenceReducer::reduce(Some(SETTINGS), None, &in_front);
    let presence = ApplicationPresenceReducer::reduce(Some(SETTINGS), Some(&previous), &observation);
    assert_eq!(presence.presence, ApplicationPresence::NotRunning);
    assert_eq!(presence.origin, ApplicationPresenceOrigin::Observed);
}

#[tokio::test]
async fn a_dead_app_the_activity_stack_still_lists_as_resumed_is_not_in_front() {
    let dump = format!("{SETTINGS_DUMP}--trail-process-list--\ninit\ncom.example\n");
    let executor = Executor::new([dump, LAUNCHER_RESOLUTION.to_owned()], "0\n");
    let provider = provider("emulator-5554", "adb", &executor, &Opener::new([]), 42, 7);

    let observation = provider.reconcile().await.unwrap();

    assert_eq!(observation.surface, ApplicationSurface::Unknown);
    assert_eq!(is_running(&observation, SETTINGS), Some(false));
}

#[tokio::test]
async fn the_push_stream_uses_filtered_logcat_and_advances_the_same_sequence() {
    let opener = Opener::new([SETTINGS_START, PERMISSION_DIALOG, HOME_START]);
    let provider = provider("emulator-5554", "adb", &idle_executor(), &opener, 99, 12);
    let mut stream = provider.observe().unwrap();

    let app = next(&mut stream).await;
    let dialog = next(&mut stream).await;
    let home = next(&mut stream).await;

    assert_eq!(app.surface, application(SETTINGS));
    assert_eq!(dialog.surface, system_ui(PERMISSION_CONTROLLER));
    assert_eq!(home.surface, ApplicationSurface::Home);
    assert_eq!([app.sequence, dialog.sequence, home.sequence], [1, 2, 3]);
    assert_eq!([app.generation, dialog.generation, home.generation], [12, 12, 12]);
    let command = opener.command.lock().unwrap().clone().unwrap();
    assert_eq!(
        command.arguments,
        [
            "-s",
            "emulator-5554",
            "logcat",
            "-T",
            "1",
            "-v",
            "brief",
            "ActivityTaskManager:I",
            "ActivityManager:I",
            "*:S",
        ]
    );
}

#[tokio::test]
async fn an_app_that_dies_is_not_running_in_front_or_behind_and_system_processes_stay_quiet() {
    let opener = Opener::new([
        SETTINGS_START,
        "I/ActivityManager(  504): Start proc 9:com.android.vending/u0a9 for service",
        "I/ActivityManager(  504): Killing 9:com.android.vending/u0a9 (adj 900): empty",
        SETTINGS_KILLED,
        SETTINGS_DIED,
        HOME_START,
        "I/ActivityTaskManager(  504): START u0 {cmp=com.example/.Main} from uid 2000",
        "I/ActivityManager(  504): Start proc 31:com.android.settings/1000 for activity",
        "I/ActivityManager(  504): Killing 31:com.android.settings/1000 (adj 700): stop",
    ]);
    let provider = provider("emulator-5554", "adb", &idle_executor(), &opener, 99, 12);
    let mut stream = provider.observe().unwrap();

    let app = next(&mut stream).await;
    assert_eq!(is_running(&app, SETTINGS), Some(true));
    // The vending start and kill emit nothing; the settings kill does, and the duplicate
    // `Force removing` line after it does not.
    let killed = next(&mut stream).await;
    assert_eq!(killed.surface, ApplicationSurface::Unknown);
    assert_eq!(is_running(&killed, SETTINGS), Some(false));
    let home = next(&mut stream).await;
    assert_eq!(home.surface, ApplicationSurface::Home);
    assert_eq!(is_running(&home, SETTINGS), Some(false));
    let example = next(&mut stream).await;
    assert_eq!(example.surface, application("com.example"));
    // Settings relaunched behind com.example, then died there: both are reported, on the surface
    // still in front.
    let relaunched = next(&mut stream).await;
    assert_eq!(relaunched.surface, application("com.example"));
    assert_eq!(is_running(&relaunched, SETTINGS), Some(true));
    let died_behind = next(&mut stream).await;
    assert_eq!(died_behind.surface, application("com.example"));
    assert_eq!(is_running(&died_behind, SETTINGS), Some(false));
    assert_eq!(died_behind.sequence, 6);

    let presence = ApplicationPresenceReducer::reduce(Some(SETTINGS), None, &home);
    assert_eq!(presence.presence, ApplicationPresence::NotRunning);
}

#[tokio::test]
async fn a_normal_stream_completion_is_surfaced_as_a_typed_transport_failure() {
    let provider = provider("emulator-5554", "adb", &idle_executor(), &Opener::new([SETTINGS_START]), 1, 1);
    let mut stream = provider.observe().unwrap();
    next(&mut stream).await;

    let error = stream.next().await.unwrap().unwrap_err();

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
}

#[tokio::test]
async fn stop_cancels_and_drains_the_underlying_event_stream() {
    let opener = Opener::never_ending();
    let provider = provider("emulator-5554", "adb", &idle_executor(), &opener, 1, 1);
    let mut stream = provider.observe().unwrap();
    let waiter = tokio::spawn(async move { stream.next().await });
    tokio::task::yield_now().await;

    provider.stop().await;
    let ended = tokio::time::timeout(Duration::from_secs(10), waiter).await.unwrap().unwrap();

    assert_eq!(ended, None);
    assert!(opener.terminated.load(Ordering::SeqCst));
}

#[test]
fn only_the_focused_shade_owns_the_screen_over_a_resumed_activity() {
    let surface = |focus: &str| {
        AndroidActivityManagerLineParser::dumpsys_surface(&format!(
            "  mCurrentFocus=Window{{42 u0 {focus}}}\n{SETTINGS_DUMP}"
        ))
    };
    assert_eq!(surface("NotificationShade"), system_ui("com.android.systemui"));
    assert_eq!(surface("StatusBar"), application(SETTINGS));
}
