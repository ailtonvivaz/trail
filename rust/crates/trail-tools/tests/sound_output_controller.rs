//! Where a device plays: who uses it, what the person chose and which outputs the host has.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, DeviceId, DeviceNamespace, EventStream, TrailErrorCode, TrailResult, event_stream};
use trail_tools::{
    HostSoundOutputs, SavedSoundOutputs, SoundOutputActivity, SoundOutputController, SoundOutputDestination,
    SoundOutputDevice, SoundOutputPolicy, SoundOutputPreference, SoundOutputProvider, SoundOutputRoute,
    SoundOutputSilence, SoundOutputStore, SoundOutputSupport,
};

const START: u64 = 1_000_000_000_000;

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
struct Provider {
    applied: Mutex<Vec<SoundOutputDestination>>,
    needs_driver: bool,
}

#[async_trait]
impl SoundOutputProvider for Provider {
    async fn support(&self, _: &DeviceId) -> SoundOutputSupport {
        SoundOutputSupport { unsupported: None, needs_driver: self.needs_driver }
    }

    async fn apply(
        &self,
        destination: &SoundOutputDestination,
        _: Option<&SoundOutputRoute>,
        _: &DeviceId,
    ) -> TrailResult<Option<SoundOutputRoute>> {
        lock(&self.applied).push(destination.clone());
        Ok(None)
    }

    fn activity(&self, _: &DeviceId) -> EventStream<SoundOutputActivity> {
        // Its sender goes with this call, which ends the stream: the device plays nothing.
        event_stream(Buffering::Newest(1)).1
    }

    async fn stopped(&self, _: &DeviceId) {}
}

struct Host {
    outputs: Mutex<Vec<SoundOutputDevice>>,
    current: Mutex<&'static str>,
    claimed: Mutex<Vec<String>>,
}

impl HostSoundOutputs for Host {
    fn outputs(&self) -> Vec<SoundOutputDevice> {
        lock(&self.outputs).clone()
    }

    fn default_output(&self) -> Option<String> {
        Some((*lock(&self.current)).to_owned())
    }

    fn claim(&self, output: &str) {
        lock(&self.claimed).push(output.to_owned());
    }
}

#[derive(Default)]
struct Store(Mutex<SavedSoundOutputs>);

impl SoundOutputStore for Store {
    fn load(&self) -> TrailResult<SavedSoundOutputs> {
        Ok(lock(&self.0).clone())
    }

    fn save(&self, outputs: &SavedSoundOutputs) -> TrailResult<()> {
        *lock(&self.0) = outputs.clone();
        Ok(())
    }
}

struct Fixture {
    device: DeviceId,
    provider: Arc<Provider>,
    host: Arc<Host>,
    store: Arc<Store>,
    clock: Arc<FakeRuntimeClock>,
    controller: SoundOutputController,
}

fn chosen(is_shared: bool) -> SoundOutputDevice {
    SoundOutputDevice { id: "chosen".to_owned(), name: "Chosen".to_owned(), is_shared }
}

impl Fixture {
    async fn new(is_shared: bool, current: &'static str, provider: Provider) -> Self {
        let device = DeviceId::new(DeviceNamespace::IosSimulator, "simulation").unwrap();
        let provider = Arc::new(provider);
        let host = Arc::new(Host {
            outputs: Mutex::new(vec![chosen(is_shared)]),
            current: Mutex::new(current),
            claimed: Mutex::default(),
        });
        let (store, clock) = (Arc::new(Store::default()), Arc::new(FakeRuntimeClock::new(START)));
        let controller = SoundOutputController::new(provider.clone(), host.clone(), store.clone(), clock.clone());
        controller.devices_observed(&HashSet::from([device.clone()])).await;
        Self { device, provider, host, store, clock, controller }
    }

    fn applied(&self) -> Vec<SoundOutputDestination> {
        lock(&self.provider.applied).clone()
    }

    async fn agent(&self, agent: Option<&str>) {
        self.controller.agent_changed(agent, Some("Agent"), &self.device).await;
    }
}

fn to_chosen() -> SoundOutputDestination {
    SoundOutputDestination::Device { id: "chosen".to_owned() }
}

#[test]
fn who_uses_the_device_and_what_the_person_chose_decide_where_it_plays() {
    use SoundOutputDestination::{Original, Silent, System};
    use SoundOutputSilence::{Agent, Person};
    let base = || SoundOutputPolicy { played: true, ..SoundOutputPolicy::new(SoundOutputPreference::default()) };
    let playing_on = |output: &str| {
        let mut policy = base();
        policy.preference.output = Some(output.to_owned());
        policy
    };
    let heard = |mut policy: SoundOutputPolicy| {
        policy.preference.mute_for_agents = false;
        policy
    };
    let agent = |policy: SoundOutputPolicy| SoundOutputPolicy { agent_using: true, ..policy };
    let away = |policy: SoundOutputPolicy| SoundOutputPolicy { output_available: false, ..policy };
    let muted = |mut policy: SoundOutputPolicy| {
        policy.preference.muted = true;
        policy
    };
    let unmuted = SoundOutputPolicy { unmuted_for_agent: true, ..agent(base()) };
    let cases = [
        ("a person", base(), Original, None, false),
        ("an agent", agent(base()), Silent, Some(Agent), true),
        ("an agent someone wants to hear", unmuted.clone(), Original, None, true),
        ("no driver", SoundOutputPolicy { can_silence: false, ..agent(base()) }, Original, None, true),
        ("agents are heard", agent(heard(base())), Original, None, false),
        ("an agent, an output chosen", agent(playing_on("chosen")), Silent, Some(Agent), true),
        ("an output chosen", playing_on("chosen"), to_chosen(), None, false),
        ("the host's output chosen", playing_on("system"), System, None, false),
        ("a chosen output away", away(playing_on("chosen")), System, None, false),
        ("sound turned off", muted(base()), Silent, Some(Person), true),
        ("sound turned off, an agent", muted(unmuted), Silent, Some(Person), true),
    ];
    for (name, policy, destination, silence, control) in cases {
        assert_eq!(
            (policy.destination(), policy.silence(), policy.shows_control()),
            (destination, silence, control),
            "{name}"
        );
    }
}

#[tokio::test]
async fn an_agents_silence_ends_only_after_it_stayed_away() {
    use SoundOutputDestination::{Original, Silent};
    let fixture = Fixture::new(false, "speakers", Provider::default()).await;
    fixture.agent(Some("a")).await;
    fixture.agent(None).await;
    let state = fixture.controller.state(&fixture.device).await;
    assert_eq!((state.silence, state.recent_agent.as_deref()), (Some(SoundOutputSilence::Agent), Some("Agent")));

    let mut changes = fixture.controller.changes(&fixture.device).await;
    assert_eq!(changes.next().await.unwrap().silence, Some(SoundOutputSilence::Agent));
    let deadline = START + SoundOutputController::AGENT_LINGER.as_nanos() as u64;
    fixture.clock.advance_to_sleep_until(deadline).await;
    assert_eq!(changes.next().await.unwrap().silence, None);
    assert_eq!(fixture.applied(), [Original, Silent, Original]);
}

#[tokio::test]
async fn another_output_keeps_an_agent_silent_and_hearing_agents_keeps_the_output() {
    let fixture = Fixture::new(false, "speakers", Provider::default()).await;
    let (controller, device) = (&fixture.controller, &fixture.device);
    fixture.agent(Some("a")).await;
    assert_eq!(controller.set_output("chosen", device).await.unwrap().silence, Some(SoundOutputSilence::Agent));
    let state = controller.set_mute_for_agents(false, device).await.unwrap();
    assert_eq!(state.silence, None);
    assert_eq!(fixture.applied().last(), Some(&to_chosen()));
    let preference = SoundOutputPreference {
        output: Some("chosen".to_owned()),
        output_name: Some("Chosen".to_owned()),
        muted: false,
        mute_for_agents: false,
    };
    assert_eq!(state.preference, preference);
    assert_eq!(lock(&fixture.store.0)[device.as_str()].preference, preference);
}

#[tokio::test]
async fn an_agent_turns_a_devices_sound_on_and_off_whatever_was_chosen_before() {
    let fixture = Fixture::new(false, "speakers", Provider::default()).await;
    let (controller, device) = (&fixture.controller, &fixture.device);
    controller.set_muted(true, device).await.unwrap();
    fixture.agent(Some("a")).await;
    let heard = controller.set_muted(false, device).await.unwrap();
    assert_eq!((heard.silence, heard.preference.muted), (None, false));

    controller.set_mute_for_agents(false, device).await.unwrap();
    let silent = controller.set_muted(true, device).await.unwrap();
    assert_eq!((silent.silence, silent.preference.muted), (Some(SoundOutputSilence::Person), true));
}

#[tokio::test]
async fn only_asking_to_hear_a_device_takes_bluetooth_headphones() {
    let cases = [
        (true, "chosen", vec!["chosen"]),
        (false, "chosen", vec![]),
        (true, "system", vec!["chosen"]),
        (true, "none", vec![]),
    ];
    for (is_shared, output, claimed) in cases {
        let fixture = Fixture::new(is_shared, "chosen", Provider::default()).await;
        let (controller, device) = (&fixture.controller, &fixture.device);
        fixture.agent(Some("a")).await;
        controller.agent_finished(device).await;
        controller.host_changed().await;
        assert_eq!(*lock(&fixture.host.claimed), Vec::<String>::new());

        controller.set_output(output, device).await.unwrap();
        assert_eq!(*lock(&fixture.host.claimed), claimed, "{output}, shared: {is_shared}");
    }
}

#[tokio::test]
async fn a_chosen_output_that_comes_back_plays_again_bluetooth_only_once_the_host_plays_on_it() {
    for is_shared in [false, true] {
        let fixture = Fixture::new(is_shared, "speakers", Provider::default()).await;
        let (controller, device) = (&fixture.controller, &fixture.device);
        controller.set_output("chosen", device).await.unwrap();
        assert_eq!(fixture.applied(), [SoundOutputDestination::Original, to_chosen()]);

        lock(&fixture.host.outputs).clear();
        controller.host_changed().await;
        assert!(!controller.state(device).await.output_available);
        assert_eq!(fixture.applied().last(), Some(&SoundOutputDestination::System));

        lock(&fixture.host.outputs).push(chosen(is_shared));
        controller.host_changed().await;
        let returned = if is_shared { SoundOutputDestination::System } else { to_chosen() };
        assert_eq!(fixture.applied().last(), Some(&returned));

        *lock(&fixture.host.current) = "chosen";
        controller.host_changed().await;
        assert_eq!(fixture.applied().last(), Some(&to_chosen()));
    }
}

#[tokio::test]
async fn without_the_driver_silence_is_refused_with_what_to_do() {
    let fixture = Fixture::new(false, "speakers", Provider { needs_driver: true, ..Provider::default() }).await;
    let refused = fixture.controller.set_muted(true, &fixture.device).await.unwrap_err();
    assert_eq!(refused.code, TrailErrorCode::CapabilityUnavailable);
    assert!(fixture.controller.set_mute_for_agents(true, &fixture.device).await.is_err());
}

#[tokio::test]
async fn a_physical_device_routed_to_the_host_follows_mute_and_output_changes() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/109
    let fixture = Fixture::new(false, "system", Provider::default()).await;
    let device = DeviceId::new(DeviceNamespace::IosDevice, "phone").unwrap();
    let controller = &fixture.controller;
    let mut changes = controller.changes(&device).await;
    assert_eq!(
        changes.next().await.unwrap().support.unsupported,
        Some(trail_tools::SoundOutputUnsupported::PhysicalDevice)
    );
    controller.devices_observed(&HashSet::from([device.clone()])).await;
    assert_eq!(controller.state(&device).await.support, SoundOutputSupport::default());
    assert_eq!(changes.next().await.unwrap().support, SoundOutputSupport::default());
    controller.set_muted(true, &device).await.unwrap();
    controller.set_output("chosen", &device).await.unwrap();
    assert_eq!(
        fixture.applied(),
        vec![
            SoundOutputDestination::Original, // The fixture's simulator.
            SoundOutputDestination::Original,
            SoundOutputDestination::Silent,
            to_chosen(),
        ]
    );
    controller.devices_observed(&HashSet::new()).await;
    assert_eq!(
        changes.next().await.unwrap().support.unsupported,
        Some(trail_tools::SoundOutputUnsupported::PhysicalDevice)
    );
}

#[tokio::test]
async fn app_outputs_start_silent_follow_their_agent_and_end_without_a_saved_route() {
    let fixture = Fixture::new(false, "chosen", Provider::default()).await;
    let controller = &fixture.controller;
    let first = DeviceId::new(DeviceNamespace::IosInstance, "a".repeat(32)).unwrap();
    let other = DeviceId::new(DeviceNamespace::AndroidInstance, "b".repeat(32)).unwrap();
    controller.instance_started(&first).await;
    controller.instance_started(&other).await;
    let mut stream = controller.changes(&first).await;
    let state = stream.next().await.unwrap();
    assert_eq!(state.silence, Some(SoundOutputSilence::Person));
    assert!(state.preference.mute_for_agents);
    assert_eq!(fixture.applied().last(), Some(&SoundOutputDestination::Silent));

    // Regular discovery must not mistake an open instance for a powered-off device.
    controller.devices_observed(&HashSet::from([fixture.device.clone()])).await;
    controller.set_output("chosen", &first).await.unwrap();
    assert_eq!(stream.next().await.unwrap().silence, None);
    assert_eq!(fixture.applied().last(), Some(&to_chosen()));
    assert_eq!(controller.state(&other).await.silence, Some(SoundOutputSilence::Person));

    controller.agent_changed(Some("agent"), Some("Agent"), &first).await;
    assert_eq!(stream.next().await.unwrap().silence, Some(SoundOutputSilence::Agent));
    assert_eq!(fixture.applied().last(), Some(&SoundOutputDestination::Silent));
    controller.set_muted(false, &first).await.unwrap();
    assert_eq!(stream.next().await.unwrap().silence, None);
    controller.agent_finished(&first).await;
    assert!(!stream.next().await.unwrap().agent_using);
    controller.set_mute_for_agents(false, &first).await.unwrap();
    assert!(!stream.next().await.unwrap().preference.mute_for_agents);
    controller.instance_stopped(&first).await;
    assert_eq!(stream.next().await, None);

    // A different device saving its choices must never serialize the temporary IDs.
    controller.set_output("chosen", &fixture.device).await.unwrap();
    assert_eq!(lock(&fixture.store.0).keys().collect::<Vec<_>>(), vec![fixture.device.as_str()]);
    controller.instance_started(&first).await;
    let next = controller.state(&first).await;
    assert!(next.preference.muted && next.preference.mute_for_agents);
    assert_eq!(next.preference.fixed_output(), None);
    controller.shutdown().await;
}
