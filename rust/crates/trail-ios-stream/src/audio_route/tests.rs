use std::sync::atomic::{AtomicUsize, Ordering};

use tokio::sync::mpsc;
use trail_base::testing::FakeRuntimeClock;

use super::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reply {
    Success,
    Failure,
    Ignored,
    ChangedOutput,
    Deferred,
    DelayedWrite,
    Notify,
    Substituted,
}

fn failure() -> TrailError {
    TrailError::new(TrailErrorCode::DeviceNotReady, "Audio input unavailable.")
}

struct FakeState {
    audio: IosSimulatorAudioState,
    next: Reply,
    writes: Vec<String>,
    observer: Option<Arc<SelectionChanged>>,
}

struct FakeAudioPort {
    state: Arc<Mutex<FakeState>>,
    pending: mpsc::UnboundedSender<RouteCompletion>,
    released: mpsc::UnboundedSender<()>,
}

struct Fake {
    port: Arc<FakeAudioPort>,
    pending: mpsc::UnboundedReceiver<RouteCompletion>,
    released: mpsc::UnboundedReceiver<()>,
}

fn state_of(input: &str, output: &str, default_input: Option<&str>) -> IosSimulatorAudioState {
    IosSimulatorAudioState {
        input: input.to_owned(),
        output: output.to_owned(),
        default_input: default_input.map(str::to_owned),
    }
}

fn replace(state: &Mutex<FakeState>, input: &str, default_input: Option<&str>) {
    let observer = {
        let mut state = state.lock().unwrap();
        let output = state.audio.output.clone();
        state.audio = state_of(input, &output, default_input);
        state.observer.clone()
    };
    if let Some(observer) = observer {
        observer(Some(input.to_owned()));
    }
}

impl FakeAudioPort {
    fn writes(&self) -> Vec<String> {
        self.state.lock().unwrap().writes.clone()
    }

    fn observing(&self) -> bool {
        self.state.lock().unwrap().observer.is_some()
    }

    fn set_next(&self, reply: Reply) {
        self.state.lock().unwrap().next = reply;
    }

    fn replace(&self, input: &str) {
        replace(&self.state, input, Some("input-b"));
    }
}

impl IosSimulatorAudioPort for FakeAudioPort {
    fn read(&self) -> TrailResult<IosSimulatorAudioState> {
        Ok(self.state.lock().unwrap().audio.clone())
    }

    fn observe(&self, on_change: SelectionChanged) -> TrailResult<()> {
        self.state.lock().unwrap().observer = Some(Arc::new(on_change));
        Ok(())
    }

    fn stop_observing(&self) {
        self.state.lock().unwrap().observer = None;
        let _ = self.released.send(());
    }

    fn route_input(&self, uid: &str, _: &DispatchQueue, completion: RouteCompletion) -> TrailResult<()> {
        let reply = {
            let mut state = self.state.lock().unwrap();
            state.writes.push(uid.to_owned());
            let reply = std::mem::replace(&mut state.next, Reply::Success);
            if !matches!(reply, Reply::Ignored | Reply::Failure | Reply::DelayedWrite) {
                let input = if reply == Reply::Substituted { "mac-microphone" } else { uid };
                let output =
                    if reply == Reply::ChangedOutput { "other".to_owned() } else { state.audio.output.clone() };
                let default_input = state.audio.default_input.clone();
                state.audio = state_of(input, &output, default_input.as_deref());
            }
            reply
        };
        match reply {
            Reply::Deferred => {
                let _ = self.pending.send(completion);
            }
            Reply::DelayedWrite => {
                let state = self.state.clone();
                let uid = uid.to_owned();
                let _ = self.pending.send(Box::new(move |result: TrailResult<()>| {
                    if result.is_ok() {
                        replace(&state, &uid, Some("input-b"));
                    }
                    completion(result);
                }));
            }
            Reply::Notify => {
                self.replace(uid);
                completion(Ok(()));
            }
            Reply::Failure => completion(Err(failure())),
            _ => completion(Ok(())),
        }
        Ok(())
    }

    fn route_output(&self, _: &str, _: &DispatchQueue, _: RouteCompletion) -> TrailResult<()> {
        panic!("the input route never routes the output")
    }
}

fn fake(input: &str, default_input: Option<&str>) -> Fake {
    let (pending, pending_receiver) = mpsc::unbounded_channel();
    let (released, released_receiver) = mpsc::unbounded_channel();
    let state = FakeState {
        audio: state_of(input, "output", default_input),
        next: Reply::Success,
        writes: Vec::new(),
        observer: None,
    };
    Fake {
        port: Arc::new(FakeAudioPort { state: Arc::new(Mutex::new(state)), pending, released }),
        pending: pending_receiver,
        released: released_receiver,
    }
}

fn plain() -> Fake {
    fake("input-a", Some("input-b"))
}

fn route_with(fake: &Fake, clock: SharedClock) -> IosSimulatorAudioRoute {
    let port = fake.port.clone();
    IosSimulatorAudioRoute::with_port(Box::new(move || Ok(port.clone() as Arc<dyn IosSimulatorAudioPort>)), clock)
}

fn route(fake: &Fake) -> IosSimulatorAudioRoute {
    route_with(fake, ContinuousRuntimeClock::shared())
}

fn quiet() -> InputChanged {
    Arc::new(|| {})
}

fn counting() -> (InputChanged, Arc<AtomicUsize>) {
    let count = Arc::new(AtomicUsize::new(0));
    let counted = count.clone();
    (
        Arc::new(move || {
            counted.fetch_add(1, Ordering::SeqCst);
        }),
        count,
    )
}

fn selection(input: &str, default_input: Option<&str>) -> IosSimulatorAudioSelection {
    IosSimulatorAudioSelection { input_uid: input.to_owned(), default_input_uid: default_input.map(str::to_owned) }
}

fn device(uid: &str) -> IosSimulatorAudioInput {
    IosSimulatorAudioInput::Device { uid: uid.to_owned() }
}

#[tokio::test]
async fn the_guest_selection_and_the_effective_mac_input_are_distinct() {
    for (input, follows) in [("input-a", false), (SYSTEM_DEFAULT, true)] {
        let fake = fake(input, Some("input-b"));
        let route = route(&fake);
        let result = route.read().await.unwrap();
        assert_eq!(result, selection(input, Some("input-b")));
        assert_eq!(result.follows_system_default(), follows);
        assert!(!route.owns_selection().await.unwrap());
        assert!(fake.port.writes().is_empty());
        assert!(!fake.port.observing());
    }
}

#[tokio::test]
async fn failure_to_resolve_the_audio_port_reaches_the_caller() {
    let error = TrailError::new(TrailErrorCode::CapabilityUnavailable, "Missing audio port.");
    let thrown = error.clone();
    let route =
        IosSimulatorAudioRoute::with_port(Box::new(move || Err(thrown.clone())), ContinuousRuntimeClock::shared());
    assert_eq!(route.read().await, Err(error));
}

#[tokio::test]
async fn a_pin_to_todays_default_switches_to_system_and_a_retry_keeps_the_original() {
    let fake = fake("input-b", Some("input-b"));
    let route = route(&fake);
    let first = route.select_host(quiet()).await.unwrap();
    let second = route.select_host(quiet()).await.unwrap();
    assert_eq!(first, selection(SYSTEM_DEFAULT, Some("input-b")));
    assert_eq!(second, first);
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT]);
    assert!(route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-b"]);
}

#[tokio::test]
async fn a_later_choice_of_a_device_keeps_the_original_input_for_restore() {
    let fake = plain();
    let route = route(&fake);
    route.select_host(quiet()).await.unwrap();
    let virtual_input = route.select(&device("trail"), quiet()).await.unwrap();
    assert_eq!(virtual_input.input_uid, "trail");
    assert!(route.owns_selection().await.unwrap());
    assert!(route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "trail", "input-a"]);
}

#[tokio::test]
async fn a_device_the_simulator_does_not_offer_puts_the_guests_input_back() {
    let fake = plain();
    let route = route(&fake);
    fake.port.set_next(Reply::Substituted);
    let error = route.select(&device("trail"), quiet()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.details.iter().any(|detail| detail.value == INPUT_NOT_OFFERED));
    assert_eq!(fake.port.read().unwrap().input, "input-a");
    assert_eq!(fake.port.writes(), ["trail", "input-a"]);
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), ["trail", "input-a"]);
    assert!(!fake.port.observing());
}

#[tokio::test]
async fn a_device_needs_no_default_input_on_the_mac() {
    let fake = fake("input-a", None);
    let route = route(&fake);
    let chosen = route.select(&device("trail"), quiet()).await.unwrap();
    assert_eq!(chosen, selection("trail", None));
    replace(&fake.port.state, "input-c", None);
    assert!(!route.owns_selection().await.unwrap());
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), ["trail"]);
}

#[tokio::test]
async fn system_needs_no_writes_and_observes_the_mac_input_until_release() {
    let fake = fake(SYSTEM_DEFAULT, Some("input-b"));
    let route = route(&fake);
    let (changed, count) = counting();
    route.select_host(changed).await.unwrap();
    replace(&fake.port.state, SYSTEM_DEFAULT, Some("input-c"));
    assert_eq!(route.read().await.unwrap(), selection(SYSTEM_DEFAULT, Some("input-c")));
    assert!(!route.restore().await.unwrap());
    fake.port.replace("input-a");
    assert_eq!(count.load(Ordering::SeqCst), 1);
    assert!(fake.port.writes().is_empty());
    assert!(!fake.port.observing());
}

#[tokio::test]
async fn an_unresolved_mac_input_fails_before_writing() {
    for default_input in [None, Some(""), Some(SYSTEM_DEFAULT)] {
        let fake = fake("input-a", default_input);
        let route = route(&fake);
        let error = route.select_host(quiet()).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
        assert!(!route.restore().await.unwrap());
        assert!(fake.port.writes().is_empty());
        assert!(!fake.port.observing());
    }
}

#[tokio::test]
async fn the_native_reply_cannot_substitute_for_reading_back_the_input() {
    let fake = plain();
    fake.port.set_next(Reply::Ignored);
    let route = route(&fake);
    let error = route.select_host(quiet()).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT]);
}

#[tokio::test]
async fn the_output_may_be_routed_while_the_input_changes() {
    let fake = plain();
    fake.port.set_next(Reply::ChangedOutput);
    let route = route(&fake);
    route.select_host(quiet()).await.unwrap();
    assert!(route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
}

#[tokio::test]
async fn a_missing_reply_respects_cancellation_and_the_deadline() {
    for cancel in [false, true] {
        let mut fake = plain();
        fake.port.set_next(Reply::Deferred);
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let route = Arc::new(route_with(&fake, clock.clone()));
        let selecting = route.clone();
        let task = tokio::spawn(async move { selecting.select_host(quiet()).await });
        let reply = fake.pending.recv().await.unwrap();
        if cancel {
            task.abort();
            assert!(task.await.unwrap_err().is_cancelled());
        } else {
            while clock.pending_sleeps() == 0 {
                tokio::task::yield_now().await;
            }
            clock.advance_to(4_000_000_000);
            let error = task.await.unwrap().unwrap_err();
            assert_eq!(error.code, TrailErrorCode::Timeout);
        }
        reply(Ok(()));
        assert!(route.restore().await.unwrap());
        assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
        assert!(!fake.port.observing());
    }
}

#[tokio::test]
async fn a_later_external_choice_wins_even_if_the_user_switches_back_to_system() {
    for switch_back in [false, true] {
        let fake = plain();
        let route = route(&fake);
        route.select_host(quiet()).await.unwrap();
        fake.port.replace("input-c");
        if switch_back {
            fake.port.replace(SYSTEM_DEFAULT);
        }
        assert!(!route.owns_selection().await.unwrap());
        assert!(!route.restore().await.unwrap());
        assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT]);
        assert!(!fake.port.observing());
    }
}

#[tokio::test]
async fn an_unavailable_default_does_not_prevent_restoring_a_fixed_device() {
    let fake = plain();
    let route = route(&fake);
    route.select_host(quiet()).await.unwrap();
    replace(&fake.port.state, SYSTEM_DEFAULT, None);
    assert!(route.owns_selection().await.unwrap());
    assert!(route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
    assert!(!fake.port.observing());
}

#[tokio::test]
async fn failed_restoration_retains_the_original_input_for_one_retry() {
    let fake = plain();
    let route = route(&fake);
    route.select_host(quiet()).await.unwrap();
    fake.port.set_next(Reply::Failure);
    assert_eq!(route.restore().await, Err(failure()));
    assert!(fake.port.observing());
    assert!(route.restore().await.unwrap());
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a", "input-a"]);
    assert!(!fake.port.observing());
}

#[tokio::test]
async fn an_outside_choice_while_restoration_is_pending_cancels_the_retry() {
    let fake = plain();
    let route = route(&fake);
    route.select_host(quiet()).await.unwrap();
    fake.port.set_next(Reply::Failure);
    assert_eq!(route.restore().await, Err(failure()));
    fake.port.replace("input-c");
    replace(&fake.port.state, SYSTEM_DEFAULT, None);
    assert!(!route.owns_selection().await.unwrap());
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
    assert!(!fake.port.observing());
}

#[tokio::test]
async fn the_routes_own_restoration_does_not_report_an_outside_change() {
    let fake = plain();
    let route = route(&fake);
    let (changed, count) = counting();
    route.select_host(changed).await.unwrap();
    fake.port.set_next(Reply::Notify);
    assert!(route.restore().await.unwrap());
    assert_eq!(count.load(Ordering::SeqCst), 0);
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
}

#[tokio::test]
async fn off_before_a_cancelled_write_takes_effect_restores_only_the_original_claim() {
    for superseded in [false, true] {
        let mut fake = plain();
        fake.port.set_next(Reply::DelayedWrite);
        let route = Arc::new(route(&fake));
        let selecting = route.clone();
        let task = tokio::spawn(async move { selecting.select_host(quiet()).await });
        let reply = fake.pending.recv().await.unwrap();
        task.abort();
        assert!(task.await.unwrap_err().is_cancelled());
        let error = route.restore().await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
        assert!(fake.port.observing());
        if superseded {
            fake.port.replace("input-c");
            fake.port.replace(SYSTEM_DEFAULT);
        }
        reply(Ok(()));
        fake.released.recv().await.unwrap();
        let expected: &[&str] = if superseded { &[SYSTEM_DEFAULT] } else { &[SYSTEM_DEFAULT, "input-a"] };
        assert_eq!(fake.port.writes(), expected);
        assert!(!fake.port.observing());
    }
}

#[tokio::test]
async fn a_second_write_waits_for_the_pending_selection_to_finish() {
    let mut fake = plain();
    fake.port.set_next(Reply::Deferred);
    let route = Arc::new(route(&fake));
    let selecting = route.clone();
    let task = tokio::spawn(async move { selecting.select_host(quiet()).await });
    let reply = fake.pending.recv().await.unwrap();
    let error = route.restore().await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT]);
    reply(Ok(()));
    task.await.unwrap().unwrap();
    fake.released.recv().await.unwrap();
    assert!(!route.restore().await.unwrap());
    assert_eq!(fake.port.writes(), [SYSTEM_DEFAULT, "input-a"]);
}
