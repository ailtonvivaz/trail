use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_android::command::SharedCommandRunner;
use trail_android::{AndroidScreenReaderConnection, AndroidTalkBackShortcut};
use trail_android_control::{
    AndroidEmulatorInputting, AndroidEmulatorKey, AndroidEmulatorTouch, AndroidEmulatorTouchPanel,
};
use trail_android_runner::{
    AndroidRunnerAccessibilityToolsConnection, AndroidRunnerClipboardToolsConnection, AndroidRunnerOutputConnection,
    AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection, AndroidRunnerSessionCleanup,
};
use trail_application::{ApplicationConnection, ApplicationLaunchOptions};
use trail_base::{
    Buffering, Capabilities, ContinuousRuntimeClock, DeviceId, DeviceNamespace, TrailError, TrailErrorCode,
    TrailResult, event_stream,
};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceLockConnection, DeviceLockErrors, DeviceLockState,
    DeviceObservedState, DeviceRestartErrors, DeviceRestartInSessionConnection, DeviceRestartResult,
};
use trail_runtime::{
    DevicePhysicalOrientation, DeviceSessionConnection, ElementGrounding, ElementTarget, ElementTargetSelectors,
    InputConnection, InputKey, InputKeyModifier, InteractivePointerContact, InteractivePointerEvent,
    InteractivePointerPhase, NormalizedPoint, PerceptionOutputConnection, PerceptionRequest, PerceptionRole,
    PerformedTouch, PhysicalInputAction, PlatformActionResult, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, PlatformPerceptionNode, PlatformPerceptionObservation, ScreenGeometry,
    ScreenOutputConnection, ScreenPixelSize, ScreenRect, SessionReadiness, SessionTeardownReport,
};

use crate::test_support::{LockedADBExecutor, NoStreamHub, session_cleanup};
use crate::{AndroidEmulatorSessionConnection, AndroidEmulatorSessionConnectionParts, AndroidSessionRestarter};

#[derive(Debug, Clone, PartialEq)]
enum Event {
    Touch(AndroidEmulatorTouch),
    Key(AndroidEmulatorKey),
}

/// Records what the locked Session asks the Emulator to inject.
struct LockedFakeEmulatorInput {
    events: Mutex<Vec<Event>>,
    has_hardware_keyboard: bool,
}

impl LockedFakeEmulatorInput {
    fn events(&self) -> Vec<Event> {
        self.events.lock().unwrap().clone()
    }
}

#[async_trait]
impl AndroidEmulatorInputting for LockedFakeEmulatorInput {
    fn touch_panel(&self) -> Option<AndroidEmulatorTouchPanel> {
        None
    }

    fn has_hardware_keyboard(&self) -> bool {
        self.has_hardware_keyboard
    }

    async fn send_touch(&self, touches: &[AndroidEmulatorTouch], _display: i64) -> TrailResult<()> {
        self.events.lock().unwrap().extend(touches.iter().copied().map(Event::Touch));
        Ok(())
    }

    async fn send_key(&self, key: AndroidEmulatorKey) -> TrailResult<()> {
        self.events.lock().unwrap().push(Event::Key(key));
        Ok(())
    }
}

#[tokio::test]
async fn page_pan_stops_on_the_target_before_lifting() {
    use crate::android_emulator_input_driver::{AndroidEmulatorInputDriver, AndroidEmulatorInputLayout};
    use crate::test_support::AutoAdvancingClock;
    use trail_base::RuntimeClock;
    use trail_runtime::{InputDuration, ScrollGesture};

    let input = Arc::new(LockedFakeEmulatorInput { events: Mutex::new(Vec::new()), has_hardware_keyboard: false });
    let panel = input.clone();
    let clock = Arc::new(AutoAdvancingClock::default());
    let driver = AndroidEmulatorInputDriver {
        input: Arc::new(move || Ok(panel.clone())),
        layout: Arc::new(|| async { Ok(AndroidEmulatorInputLayout::new(1000, 2000, 0, None)) }.boxed()),
        clock: clock.clone(),
    };
    driver
        .pan(ScrollGesture {
            from: NormalizedPoint::new(0.5, 0.8).unwrap(),
            to: NormalizedPoint::new(0.5, 0.2).unwrap(),
            duration: InputDuration::new(96).unwrap(),
        })
        .await
        .unwrap();
    let touches: Vec<_> = input
        .events()
        .into_iter()
        .map(|event| {
            let Event::Touch(touch) = event else { panic!("expected a touch") };
            (touch.y, touch.pressure)
        })
        .collect();
    assert_eq!(touches[0], (1600, 1));
    assert_eq!(touches[touches.len() - 2..], [(400, 1), (400, 0)]);
    assert!(touches.windows(2).all(|pair| pair[0].0 >= pair[1].0));
    assert!(clock.now() > 96_000_000);
}

#[derive(Default)]
struct Counts {
    input: usize,
    perception: usize,
    ping: usize,
    shutdown: usize,
}

#[derive(Default)]
struct LockedFakeRunner {
    counts: Mutex<Counts>,
    /// Every interactive pointer frame the Runner got (it takes one finger).
    pointers: Mutex<Vec<InteractivePointerEvent>>,
    actions: Mutex<Vec<PlatformInputAction>>,
}

impl LockedFakeRunner {
    fn input_count(&self) -> usize {
        self.counts.lock().unwrap().input
    }

    fn perception_count(&self) -> usize {
        self.counts.lock().unwrap().perception
    }

    fn ping_count(&self) -> usize {
        self.counts.lock().unwrap().ping
    }

    fn shutdown_count(&self) -> usize {
        self.counts.lock().unwrap().shutdown
    }

    fn pointer_events(&self) -> Vec<InteractivePointerEvent> {
        self.pointers.lock().unwrap().clone()
    }

    fn actions(&self) -> Vec<PlatformInputAction> {
        self.actions.lock().unwrap().clone()
    }

    fn geometry() -> ScreenGeometry {
        ScreenGeometry::new(
            ScreenRect::new(0.0, 0.0, 1_080.0 / 2.625, 2_400.0 / 2.625).unwrap(),
            Some(ScreenPixelSize::new(1_080, 2_400).unwrap()),
            2.625,
            Some(DevicePhysicalOrientation::Portrait),
            None,
            None,
        )
        .unwrap()
    }
}

impl Capabilities for LockedFakeRunner {}

#[async_trait]
impl DeviceSessionConnection for LockedFakeRunner {
    async fn ping(&self) -> TrailResult<()> {
        self.counts.lock().unwrap().ping += 1;
        Ok(())
    }

    async fn shutdown(&self) -> SessionTeardownReport {
        self.counts.lock().unwrap().shutdown += 1;
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerRecoverableConnection for LockedFakeRunner {
    async fn recover_absence(&self) -> SessionTeardownReport {
        SessionTeardownReport::clean()
    }
}

#[async_trait]
impl AndroidRunnerOutputConnection for LockedFakeRunner {
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        Ok(Self::geometry())
    }

    async fn capture_perception(&self, request: PerceptionRequest) -> TrailResult<PlatformPerceptionObservation> {
        self.counts.lock().unwrap().perception += 1;
        let geometry = Self::geometry();
        Ok(PlatformPerceptionObservation::new(
            request.application_id,
            geometry,
            vec![PlatformPerceptionNode::new(
                0,
                None,
                PerceptionRole::Application,
                "Application",
                geometry.viewport_in_screen_points,
                true,
            )],
        ))
    }
}

#[async_trait]
impl InputConnection for LockedFakeRunner {
    async fn perform_input(&self, request: PlatformInputActionRequest) -> Result<PlatformActionResult, TrailError> {
        self.actions.lock().unwrap().push(request.action);
        self.counts.lock().unwrap().input += 1;
        Ok(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 0,
            dispatch_nanoseconds: 1,
            touches: Vec::new(),
        })
    }

    async fn perform_interactive_pointer(&self, event: InteractivePointerEvent) -> Result<(), TrailError> {
        self.pointers.lock().unwrap().push(event);
        self.counts.lock().unwrap().input += 1;
        Ok(())
    }
}

impl AndroidRunnerSessionCapabilityConnection for LockedFakeRunner {}

struct LockedConnectionFixture {
    cleanup: Arc<AndroidRunnerSessionCleanup>,
    executor: Arc<LockedADBExecutor>,
    raw: Arc<LockedFakeRunner>,
    input: Arc<LockedFakeEmulatorInput>,
    connection: Arc<AndroidEmulatorSessionConnection>,
}

impl LockedConnectionFixture {
    fn new() -> Self {
        Self::with_hardware_keyboard(true)
    }

    fn with_hardware_keyboard(has_hardware_keyboard: bool) -> Self {
        let input = Arc::new(LockedFakeEmulatorInput { events: Mutex::default(), has_hardware_keyboard });
        let executor = Arc::new(LockedADBExecutor::default());
        let runner: SharedCommandRunner = executor.clone();
        let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap();
        let cleanup = session_cleanup(&device_id, runner.clone());
        let mut parts = AndroidEmulatorSessionConnectionParts::new(
            None,
            cleanup.clone(),
            "adb",
            "emulator-5554",
            1_000_000_000,
            runner,
            ContinuousRuntimeClock::shared(),
        );
        parts.stream_hub = Some(Arc::new(NoStreamHub::default()));
        parts.emulator_input = Some({
            let input = input.clone();
            Arc::new(move || Ok(input.clone() as Arc<dyn AndroidEmulatorInputting>))
        });
        Self {
            cleanup,
            executor,
            raw: Arc::new(LockedFakeRunner::default()),
            input,
            connection: AndroidEmulatorSessionConnection::new(parts),
        }
    }
}

fn request(action_id: &str, action: PlatformInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: action_id.to_owned(),
        action,
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn touch(x: i64, y: i64, identifier: i64, pressure: i64) -> Event {
    Event::Touch(AndroidEmulatorTouch { x, y, identifier, pressure })
}

fn single_pointer(
    gesture_id: &str,
    sequence: u64,
    phase: InteractivePointerPhase,
    at: NormalizedPoint,
) -> InteractivePointerEvent {
    InteractivePointerEvent::new(gesture_id, sequence, vec![InteractivePointerContact::new(0, phase, at).unwrap()])
        .unwrap()
}

/// One interactive frame from `(id, phase, x, y)` per finger.
fn pointer_frame(
    gesture_id: &str,
    sequence: u64,
    fingers: &[(u8, InteractivePointerPhase, f64, f64)],
) -> InteractivePointerEvent {
    let contacts = fingers
        .iter()
        .map(|&(id, phase, x, y)| InteractivePointerContact::new(id, phase, point(x, y)).unwrap())
        .collect();
    InteractivePointerEvent::new(gesture_id, sequence, contacts).unwrap()
}

fn expect_reason(result: Result<(), TrailError>, reason: &str) {
    let error = result.expect_err(&format!("Expected the operation to fail with {reason}."));
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some(reason));
}

fn expect_locked(result: Result<(), TrailError>) {
    expect_reason(result, TrailError::DEVICE_LOCKED_REASON);
}

/// Directed edits never fall back to the emulator keyboard.
#[tokio::test]
async fn directed_input() {
    let fixture = LockedConnectionFixture::new();
    assert_eq!(fixture.connection.element_grounding(), ElementGrounding::Runtime);
    let target = ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some("email".to_owned()),
        role: Some(PerceptionRole::TextField),
        ..Default::default()
    })
    .unwrap();
    let actions = vec![
        PlatformInputAction::Element(PlatformElementInputAction::Fill {
            application_id: "com.example".to_owned(),
            target: target.clone(),
            text: "A".to_owned(),
        }),
        PlatformInputAction::Element(PlatformElementInputAction::Type {
            application_id: "com.example".to_owned(),
            target,
            text: "B".to_owned(),
        }),
    ];
    for action in &actions {
        let error = fixture.connection.perform_input(request("locked", action.clone())).await.unwrap_err();
        assert_eq!(error, TrailError::device_locked("elementInput"));
    }
    fixture.connection.begin_unlocking();
    fixture.connection.activate_runner(fixture.raw.clone());
    for action in &actions {
        fixture.connection.perform_input(request("edit", action.clone())).await.unwrap();
    }
    assert_eq!(fixture.raw.actions(), actions);
    assert!(fixture.input.events().is_empty());
    fixture.connection.shutdown().await;
}

/// A locked Session pings over ADB, reads its geometry over ADB and reports the lock.
#[tokio::test]
async fn locked_session_is_usable() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.ping().await.unwrap();
    fixture.connection.confirm_lease_readiness().await.unwrap();
    assert_eq!(fixture.connection.device_lock_state().await, DeviceLockState::Locked);
    let geometry = ScreenOutputConnection::screen_geometry(fixture.connection.as_ref()).await.unwrap();
    assert_eq!(geometry.pixel_size, Some(ScreenPixelSize::new(1_080, 2_400).unwrap()));
    assert_eq!(geometry.scale, 2.625);
    assert_eq!(fixture.executor.count("dumpsys"), 1);
    fixture.connection.shutdown().await;
}

/// What needs the Runner fails with device_locked, retryable, while locked.
#[tokio::test]
async fn runner_capabilities_say_locked() {
    let fixture = LockedConnectionFixture::new();
    let connection = fixture.connection.as_ref();

    expect_locked(connection.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.map(|_| ()));
    expect_locked(connection.read_clipboard().await.map(|_| ()));
    expect_locked(connection.capture_accessibility_tree(10, 10).await.map(|_| ()));
    expect_locked(connection.launch_application("com.example", ApplicationLaunchOptions::default()).await);
    let tap = PlatformInputAction::Element(PlatformElementInputAction::Tap {
        application_id: "com.example".to_owned(),
        target: ElementTarget::new(ElementTargetSelectors { label: Some("OK".to_owned()), ..Default::default() })
            .unwrap(),
    });
    expect_locked(connection.perform_input(request("action-1", tap)).await.map(|_| ()));
    // Capability listing stays answerable: the tools are just not ready yet.
    assert!(!connection.supports_accessibility_tools().await.unwrap());
    assert!(!connection.supports_clipboard_tools().await.unwrap());
    connection.shutdown().await;
}

/// The mirror's pointer is injected by the Emulator in the native panel's pixels.
#[tokio::test]
async fn pointer_goes_to_emulator() {
    let fixture = LockedConnectionFixture::new();
    let at = point(0.5, 0.25);
    for (sequence, phase) in
        [InteractivePointerPhase::Began, InteractivePointerPhase::Moved, InteractivePointerPhase::Ended]
            .into_iter()
            .enumerate()
    {
        fixture
            .connection
            .perform_interactive_pointer(single_pointer("gesture-1", sequence as u64 + 1, phase, at))
            .await
            .unwrap();
    }

    assert_eq!(fixture.input.events(), vec![touch(540, 600, 0, 1), touch(540, 600, 0, 1), touch(540, 600, 0, 0)]);
    // The native panel and rotation were read once for the whole gesture.
    assert_eq!(fixture.executor.count("dumpsys"), 1);
    assert_eq!(fixture.raw.input_count(), 0);
    fixture.connection.shutdown().await;
}

/// With the Runner active, one finger still goes through the Emulator, and a finger that joins
/// stays there.
#[tokio::test]
async fn one_finger_and_joining_finger_stay_on_emulator() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.activate_runner(fixture.raw.clone());
    let connection = fixture.connection.as_ref();
    use InteractivePointerPhase::{Began, Ended, Moved};

    connection.perform_interactive_pointer(pointer_frame("g", 1, &[(0, Began, 0.5, 0.25)])).await.unwrap();
    connection.perform_interactive_pointer(pointer_frame("g", 2, &[(0, Moved, 0.5, 0.25)])).await.unwrap();
    assert!(fixture.raw.pointer_events().is_empty());
    assert_eq!(fixture.input.events(), vec![touch(540, 600, 0, 1), touch(540, 600, 0, 1)]);

    connection
        .perform_interactive_pointer(pointer_frame("g", 3, &[(0, Moved, 0.5, 0.25), (1, Began, 0.25, 0.5)]))
        .await
        .unwrap();
    connection
        .perform_interactive_pointer(pointer_frame("g", 4, &[(0, Ended, 0.5, 0.25), (1, Moved, 0.25, 0.5)]))
        .await
        .unwrap();
    connection.perform_interactive_pointer(pointer_frame("g", 5, &[(1, Ended, 0.25, 0.5)])).await.unwrap();
    assert!(fixture.raw.pointer_events().is_empty());
    assert!(fixture.input.events().contains(&touch(270, 1_200, 1, 1)));
    assert_eq!(fixture.input.events().last(), Some(&touch(270, 1_200, 1, 0)));
    connection.shutdown().await;
}

/// Shutdown lifts every finger still down through the Emulator.
#[tokio::test]
async fn shutdown_lifts_fingers() {
    let fixture = LockedConnectionFixture::new();
    use InteractivePointerPhase::Began;
    fixture
        .connection
        .perform_interactive_pointer(pointer_frame("g", 1, &[(2, Began, 0.5, 0.25), (4, Began, 0.25, 0.5)]))
        .await
        .unwrap();
    fixture.connection.shutdown().await;
    let events = fixture.input.events();
    assert_eq!(events[events.len() - 2..], [touch(540, 600, 2, 0), touch(270, 1_200, 4, 0)]);
}

/// Taps, typed text and system buttons are injected by the Emulator while locked.
#[tokio::test]
async fn finite_input_goes_to_emulator() {
    let fixture = LockedConnectionFixture::new();
    let actions = vec![
        PhysicalInputAction::Tap { point: point(0.0, 1.0) },
        PhysicalInputAction::TypeFocused { text: "1111".to_owned() },
        PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: HashSet::new() },
        PhysicalInputAction::Home,
        PhysicalInputAction::Back { best_effort: false },
        PhysicalInputAction::AppSwitcher,
    ];
    for (index, action) in actions.into_iter().enumerate() {
        fixture
            .connection
            .perform_input(request(&format!("action-{index}"), PlatformInputAction::Physical(action)))
            .await
            .unwrap();
    }

    assert_eq!(
        fixture.input.events(),
        vec![
            touch(0, 2_399, 0, 1),
            touch(0, 2_399, 0, 0),
            Event::Key(AndroidEmulatorKey::Text("1111".to_owned())),
            Event::Key(AndroidEmulatorKey::Press("Enter".to_owned())),
            Event::Key(AndroidEmulatorKey::Press("GoHome".to_owned())),
            Event::Key(AndroidEmulatorKey::Press("GoBack".to_owned())),
            Event::Key(AndroidEmulatorKey::Press("AppSwitch".to_owned())),
        ]
    );
    assert_eq!(fixture.raw.input_count(), 0);
    fixture.connection.shutdown().await;
}

/// A key with a modifier is held between its two edges, inside the modifier's: an instant press is
/// lost now and then when another shortcut comes right before it.
#[tokio::test]
async fn a_shortcut_holds_its_key_and_releases_everything() {
    let fixture = LockedConnectionFixture::new();
    let shortcut =
        PhysicalInputAction::PressKey { key: InputKey::ArrowLeft, modifiers: HashSet::from([InputKeyModifier::Shift]) };
    fixture
        .connection
        .perform_input(request("action-shortcut", PlatformInputAction::Physical(shortcut)))
        .await
        .unwrap();

    let key = |edge: fn(String) -> AndroidEmulatorKey, name: &str| Event::Key(edge(name.to_owned()));
    assert_eq!(
        fixture.input.events(),
        [
            key(AndroidEmulatorKey::Down, "Shift"),
            key(AndroidEmulatorKey::Down, "ArrowLeft"),
            key(AndroidEmulatorKey::Up, "ArrowLeft"),
            key(AndroidEmulatorKey::Up, "Shift"),
        ]
    );
    fixture.connection.shutdown().await;
}

/// A touch injected by the Emulator reports the touch it made; a key reports none.
#[tokio::test]
async fn emulator_touch_is_reported() {
    let fixture = LockedConnectionFixture::new();
    let at = point(0.25, 0.5);
    let tap = fixture
        .connection
        .perform_input(request(
            "action-tap",
            PlatformInputAction::Physical(PhysicalInputAction::DoubleTap { point: at }),
        ))
        .await
        .unwrap();
    let key = fixture
        .connection
        .perform_input(request(
            "action-key",
            PlatformInputAction::Physical(PhysicalInputAction::PressKey {
                key: InputKey::Return,
                modifiers: HashSet::new(),
            }),
        ))
        .await
        .unwrap();

    assert_eq!(tap.touches, vec![PerformedTouch::double_tap(at, 0)]);
    assert!(key.touches.is_empty());
    fixture.connection.shutdown().await;
}

/// Once the Runner is ready, geometry and perception move to it; the live pointer stays on the
/// Emulator.
#[tokio::test]
async fn runner_takes_over_after_unlock() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.begin_unlocking();
    assert_eq!(fixture.connection.device_lock_state().await, DeviceLockState::Unlocking);
    expect_reason(
        fixture.connection.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.map(|_| ()),
        "device_unlocking",
    );

    fixture.connection.activate_runner(fixture.raw.clone());
    assert_eq!(fixture.connection.device_lock_state().await, DeviceLockState::Unlocked);
    fixture
        .connection
        .perform_interactive_pointer(single_pointer("gesture-2", 1, InteractivePointerPhase::Began, point(0.5, 0.5)))
        .await
        .unwrap();
    fixture.connection.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.unwrap();
    ScreenOutputConnection::screen_geometry(fixture.connection.as_ref()).await.unwrap();
    fixture.connection.ping().await.unwrap();

    // The live pointer stays on the Emulator even with the Runner ready; perception and ping move.
    assert_eq!(fixture.input.events(), vec![touch(540, 1_200, 0, 1)]);
    assert_eq!(fixture.raw.input_count(), 0);
    assert_eq!(fixture.raw.perception_count(), 1);
    assert_eq!(fixture.raw.ping_count(), 1);
    fixture.connection.shutdown().await;
}

/// A Runner that failed after the unlock fails the Session's ping.
#[tokio::test]
async fn failed_runner_fails_ping() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.begin_unlocking();
    fixture
        .connection
        .fail_runner(TrailError::new(TrailErrorCode::RunnerUnavailable, "Injected launch failure.").retryable(true));
    assert!(fixture.connection.ping().await.is_err());
    assert!(fixture.connection.confirm_lease_readiness().await.is_err());
    fixture.connection.shutdown().await;
}

/// A restart inside the Session drops the Runner, answers device_restarting while booting, and
/// resumes.
#[tokio::test]
async fn restart_inside_session() {
    let fixture = LockedConnectionFixture::new();
    let connection = fixture.connection.clone();
    assert!(fixture.cleanup.attach_connection(fixture.raw.clone()));
    connection.activate_runner(fixture.raw.clone());
    let (booting_sender, mut booting) = event_stream::<()>(Buffering::Unbounded);
    let (released_sender, released) = event_stream::<()>(Buffering::Unbounded);
    let released = Arc::new(tokio::sync::Mutex::new(released));
    let resumed: Arc<Mutex<Vec<Option<String>>>> = Arc::default();
    let mut init = DeviceDescriptorInit::new(
        DeviceId::new(DeviceNamespace::AndroidEmulator, "Pixel_API_36").unwrap(),
        "Pixel_API_36",
        "Android 16",
        DeviceObservedState::Started,
        2,
    );
    init.boot_identity = Some("new-boot".to_owned());
    init.session_readiness = SessionReadiness::Ready;
    let device = DeviceDescriptor::new(init).unwrap();
    connection.attach_restarter(AndroidSessionRestarter {
        reboot: Arc::new(move || {
            let (booting_sender, released, device) = (booting_sender.clone(), released.clone(), device.clone());
            async move {
                booting_sender.send(());
                released.lock().await.next().await;
                Ok(DeviceRestartResult { device, was_stopped: false })
            }
            .boxed()
        }),
        resume_runner: Arc::new({
            let resumed = resumed.clone();
            move |connection, boot| {
                resumed.lock().unwrap().push(boot);
                async move {
                    connection.finish_reboot(true);
                    true
                }
                .boxed()
            }
        }),
    });

    let restart = tokio::spawn({
        let connection = connection.clone();
        async move { connection.restart_in_session().await }
    });
    booting.next().await;
    assert_eq!(fixture.raw.shutdown_count(), 1);
    connection.ping().await.unwrap();
    connection.confirm_lease_readiness().await.unwrap();
    expect_reason(
        connection.capture_perception(&PerceptionRequest::new("com.example").unwrap()).await.map(|_| ()),
        TrailError::DEVICE_RESTARTING_REASON,
    );
    expect_reason(
        connection
            .perform_interactive_pointer(single_pointer(
                "gesture-boot",
                1,
                InteractivePointerPhase::Began,
                point(0.5, 0.5),
            ))
            .await,
        TrailError::DEVICE_RESTARTING_REASON,
    );
    assert!(connection.restart_in_session().await.is_err());

    released_sender.send(());
    let result = restart.await.unwrap().unwrap();
    assert_eq!(result.device.boot_identity.as_deref(), Some("new-boot"));
    assert_eq!(*resumed.lock().unwrap(), vec![Some("new-boot".to_owned())]);
    assert_eq!(connection.device_lock_state().await, DeviceLockState::Locked);
    assert_eq!(fixture.raw.ping_count(), 0);
    // The new boot takes a Runner again, as after an unlock.
    connection.activate_runner(fixture.raw.clone());
    connection.ping().await.unwrap();
    assert_eq!(fixture.raw.ping_count(), 1);
    connection.shutdown().await;
}

/// A restart whose reboot fails leaves the Session failed, so its next ping retires it.
#[tokio::test]
async fn failed_restart_fails_session() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.attach_restarter(AndroidSessionRestarter {
        reboot: Arc::new(|| {
            async { Err(TrailError::new(TrailErrorCode::Timeout, "Injected boot timeout.").retryable(true)) }.boxed()
        }),
        resume_runner: Arc::new(|_, _| async { false }.boxed()),
    });
    assert!(fixture.connection.restart_in_session().await.is_err());
    assert!(fixture.connection.ping().await.is_err());
    fixture.connection.shutdown().await;
}

/// A TalkBack command on an Emulator without a hardware keyboard fails with the reason, sending
/// no key.
#[tokio::test]
async fn talkback_shortcut_needs_hardware_keyboard() {
    // TalkBack ignores keys from an Emulator without `hw.keyboard`: a chord sent there moves
    // nothing and says nothing, so the command fails with the reason before any key is sent.
    let fixture = LockedConnectionFixture::with_hardware_keyboard(false);
    let error = fixture.connection.send_talkback_shortcut(AndroidTalkBackShortcut::NEXT).await.unwrap_err();
    assert_eq!(error, AndroidEmulatorSessionConnection::hardware_keyboard_off());
    assert!(fixture.input.events().is_empty());
}

/// A TalkBack command on an Emulator with a hardware keyboard is sent as its chord.
#[tokio::test]
async fn talkback_shortcut_with_hardware_keyboard() {
    let fixture = LockedConnectionFixture::new();
    fixture.connection.send_talkback_shortcut(AndroidTalkBackShortcut::NEXT).await.unwrap();
    let shortcut = AndroidTalkBackShortcut::NEXT;
    assert!(fixture.input.events().contains(&Event::Key(AndroidEmulatorKey::Down(shortcut.key.to_owned()))));
}
