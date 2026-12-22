use async_trait::async_trait;
use std::collections::{BTreeSet, HashMap};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use trail_base::testing::FakeRuntimeClock;
use trail_base::{Buffering, DeviceId, DeviceNamespace, EventSender, event_stream};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, PhysicalDeviceConnection,
};
use trail_react_native::{
    HostMetroPorts, ListeningProcess, ListeningSockets, MetroEndpoint, MetroHttpError, MetroHttpFetching,
    MetroInspectorClient, MetroTarget, ReactNativeDeviceIdentity, ReactNativeDeviceLog,
    ReactNativeInspectionState, ReactNativeInspectorLocator, ReactNativeLocated, ReactNativeLogMarking,
    ReactNativeOwnershipOutcome, ReactNativeOwnershipProof, ReactNativePlatform, ReactNativeTargetCapabilities,
    ReactNativeTargetMatch, ReactNativeTargetMatcher, ReactNativeTargetOwnership, SystemListeningSockets,
};

/// `/json/list` as Metro (Expo SDK 57, RN 0.86) answered with the sample app running on an
/// iPhone 17 Pro simulator and an Android API 36 emulator at the same time.
const LIVE_TARGETS: &str = r#"
[
  {"id":"4a9797838b2d9e73fe6b15653fe48006b0dea4e2-1","title":"com.example.app (iPhone 17 Pro)",
   "description":"React Native Bridgeless [C++ connection]","appId":"com.example.app","type":"node",
   "devtoolsFrontendUrl":"/debugger-frontend/rn_fusebox.html?ws=%2Finspector%2Fdebug","deviceName":"iPhone 17 Pro",
   "reactNative":{"logicalDeviceId":"4a9797838b2d9e73fe6b15653fe48006b0dea4e2",
     "capabilities":{"nativePageReloads":true,"nativeSourceCodeFetching":false,"supportsMultipleDebuggers":true}},
   "webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=4a9797838b2d9e73fe6b15653fe48006b0dea4e2&page=1"},
  {"id":"cefbf297e8bdb9748913fe4009f25eb384652f1f-1","title":"com.example.app (Google sdk_gphone64_arm64)",
   "description":"React Native Bridgeless [C++ connection]","appId":"com.example.app","type":"node",
   "devtoolsFrontendUrl":"/debugger-frontend/rn_fusebox.html","deviceName":"sdk_gphone64_arm64 - 16 - API 36",
   "reactNative":{"logicalDeviceId":"cefbf297e8bdb9748913fe4009f25eb384652f1f",
     "capabilities":{"nativePageReloads":true,"nativeSourceCodeFetching":false,"supportsMultipleDebuggers":true}},
   "webSocketDebuggerUrl":"ws://127.0.0.1:8081/inspector/debug?device=cefbf297e8bdb9748913fe4009f25eb384652f1f&page=1"}
]
"#;

const APP: &str = "com.example.app";

fn live() -> Vec<MetroTarget> {
    serde_json::from_str(LIVE_TARGETS).unwrap()
}

fn target(id: &str, device_name: &str) -> MetroTarget {
    MetroTarget {
        id: id.into(),
        title: format!("{APP} ({device_name})"),
        description: "React Native Bridgeless [C++ connection]".into(),
        app_id: Some(APP.into()),
        device_name: Some(device_name.into()),
        logical_device_id: id.split('-').next().map(str::to_owned),
        web_socket_debugger_url: "ws://127.0.0.1:8081/inspector/debug?device=x&page=1".into(),
        capabilities: ReactNativeTargetCapabilities {
            supports_multiple_debuggers: true,
            native_page_reloads: true,
        },
    }
}

fn exclusive(id: &str, device_name: &str) -> MetroTarget {
    let mut target = target(id, device_name);
    target.capabilities.supports_multiple_debuggers = false;
    target
}

fn ios(name: &str) -> ReactNativeDeviceIdentity {
    ReactNativeDeviceIdentity::new(ReactNativePlatform::Ios, name)
}

fn android(name: &str) -> ReactNativeDeviceIdentity {
    ReactNativeDeviceIdentity::new(ReactNativePlatform::Android, name)
}

fn match_app(targets: &[MetroTarget], identity: &ReactNativeDeviceIdentity) -> ReactNativeTargetMatch {
    ReactNativeTargetMatcher::match_target(targets, APP, identity)
}

#[test]
fn decodes_metros_live_list() {
    let targets = live();
    assert_eq!(targets.len(), 2);
    assert_eq!(targets[0].app_id.as_deref(), Some(APP));
    assert_eq!(targets[0].logical_device_id.as_deref(), Some("4a9797838b2d9e73fe6b15653fe48006b0dea4e2"));
    assert!(targets[0].capabilities.supports_multiple_debuggers);
    assert_eq!(targets[1].device_name.as_deref(), Some("sdk_gphone64_arm64 - 16 - API 36"));
}

#[test]
fn each_device_resolves_its_own_target() {
    let targets = live();
    assert_eq!(match_app(&targets, &ios("iPhone 17 Pro")), ReactNativeTargetMatch::Matched(targets[0].clone()));
    assert_eq!(
        match_app(&targets, &android("sdk_gphone64_arm64")),
        ReactNativeTargetMatch::Matched(targets[1].clone())
    );
}

#[test]
fn another_app_or_device_is_not_found() {
    let targets = live();
    assert_eq!(
        ReactNativeTargetMatcher::match_target(&targets, "com.example.other", &ios("iPhone 17 Pro")),
        ReactNativeTargetMatch::NotFound
    );
    assert_eq!(match_app(&targets, &ios("iPhone 18 Pro")), ReactNativeTargetMatch::NotFound);
    // A model that is only a prefix of RN's token must not match.
    assert_eq!(match_app(&targets, &android("sdk_gphone64")), ReactNativeTargetMatch::NotFound);
}

/// `/json/list` as Metro (Expo SDK 58, RN 0.88) answered for a moto g54 over `adb reverse`.
#[test]
fn a_physical_android_model_with_spaces_matches_as_whole_words() {
    let mut moto = target("facbc6fb7bab11e8caa5dc70e60e0de02bdf0537-1", "moto g54 5G - 15 - API 35");
    moto.title = format!("{APP} (motorola moto g54 5G)");
    let mut targets = live();
    targets.push(moto.clone());
    assert_eq!(match_app(&targets, &android("moto g54 5G")), ReactNativeTargetMatch::Matched(moto));
    assert_eq!(match_app(&targets, &android("moto g5")), ReactNativeTargetMatch::NotFound);
}

#[test]
fn two_emulators_of_the_same_model_are_ambiguous() {
    let first = target("aaa-1", "sdk_gphone64_arm64 - 16 - API 36");
    let second = target("bbb-1", "sdk_gphone64_arm64 - 16 - API 36");
    assert_eq!(
        match_app(&[first.clone(), second.clone()], &android("sdk_gphone64_arm64")),
        ReactNativeTargetMatch::Ambiguous(vec![first, second])
    );
}

#[test]
fn several_pages_of_one_app_instance_resolve_to_the_newest() {
    let old = target("aaa-1", "iPhone 17 Pro");
    let new = target("aaa-3", "iPhone 17 Pro");
    assert_eq!(match_app(&[new.clone(), old], &ios("iPhone 17 Pro")), ReactNativeTargetMatch::Matched(new));
}

struct FakeMetroHttp {
    responses: HashMap<&'static str, (&'static str, u16)>,
    failure: bool,
}

#[async_trait]
impl MetroHttpFetching for FakeMetroHttp {
    async fn get(&self, url: &str) -> Result<(Vec<u8>, u16), MetroHttpError> {
        if self.failure {
            return Err(MetroHttpError("cannot connect to host".into()));
        }
        let path = url.strip_prefix("http://127.0.0.1:8081").unwrap();
        Ok(self.responses.get(path).map_or((Vec::new(), 404), |(body, code)| (body.as_bytes().to_vec(), *code)))
    }
}

fn client(responses: &[(&'static str, &'static str)], failure: bool) -> MetroInspectorClient {
    let responses = responses.iter().map(|(path, body)| (*path, (*body, 200))).collect();
    MetroInspectorClient::new(Arc::new(FakeMetroHttp { responses, failure }))
}

#[tokio::test]
async fn a_running_metro_lists_its_targets() {
    let client = client(&[("/status", "packager-status:running"), ("/json/list", LIVE_TARGETS)], false);
    assert_eq!(client.targets(&MetroEndpoint::new(8081)).await.unwrap().len(), 2);
}

#[tokio::test]
async fn nothing_listening_or_not_metro_is_no_metro() {
    let endpoint = MetroEndpoint::new(8081);
    assert_eq!(client(&[], true).targets(&endpoint).await, None);
    assert_eq!(client(&[("/status", "<html>dev server</html>")], false).targets(&endpoint).await, None);
}

#[test]
fn the_origin_is_the_endpoints_own_base_url() {
    assert_eq!(MetroEndpoint::new(8081).origin(), "http://127.0.0.1:8081");
    assert_eq!(MetroEndpoint { host: "127.0.0.1".into(), port: 19000 }.to_string(), "127.0.0.1:19000");
}

/// Answers by port: one Metro per port, each with its own targets.
struct PortedMetroHttp(HashMap<u16, String>);

#[async_trait]
impl MetroHttpFetching for PortedMetroHttp {
    async fn get(&self, url: &str) -> Result<(Vec<u8>, u16), MetroHttpError> {
        let (port, path) = url.strip_prefix("http://127.0.0.1:").unwrap().split_once('/').unwrap();
        let Some(list) = self.0.get(&port.parse().unwrap()) else {
            return Err(MetroHttpError("cannot connect to host".into()));
        };
        let body = if path == "status" { "packager-status:running" } else { list };
        Ok((body.as_bytes().to_vec(), 200))
    }
}

struct Sockets(Vec<(u32, &'static str, u16)>);

impl ListeningSockets for Sockets {
    fn listening(&self) -> Vec<ListeningProcess> {
        self.0.iter().map(|&(pid, name, port)| ListeningProcess { pid, name: name.into(), port }).collect()
    }
}

#[test]
fn a_listening_socket_of_a_process_is_read_from_the_system() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let pid = std::process::id();
    let own = SystemListeningSockets.listening().into_iter().find(|socket| socket.pid == pid && socket.port == port);
    // Found by the process's own name too, as Metro is by `node`.
    let name = own.expect("this process's listening socket").name;
    assert!(HostMetroPorts::default().listening_ports(&[&name]).contains(&port));
}

#[test]
fn candidates_start_at_metros_default_port() {
    let ports = HostMetroPorts::new(Arc::new(Sockets(vec![
        (1, "node", 9000),
        (2, "bun", 8090),
        (3, "node", 8081),
        (4, "python", 7000),
    ])));
    let candidates: Vec<u16> = ports.candidates().iter().map(|endpoint| endpoint.port).collect();
    assert_eq!(candidates, [8081, 8090, 9000]);
    assert_eq!(ports.listening_process_ids(8081).into_iter().collect::<Vec<_>>(), [3]);
    assert!(ports.listening_process_ids(7000).is_empty());
}

fn list(targets: &[MetroTarget]) -> String {
    let items: Vec<serde_json::Value> = targets
        .iter()
        .map(|target| {
            serde_json::json!({
                "id": target.id, "title": target.title, "description": "", "appId": target.app_id,
                "deviceName": target.device_name,
                "webSocketDebuggerUrl": target.web_socket_debugger_url,
                "reactNative": {
                    "logicalDeviceId": target.logical_device_id,
                    "capabilities": {
                        "nativePageReloads": true,
                        "supportsMultipleDebuggers": target.capabilities.supports_multiple_debuggers,
                    },
                },
            })
        })
        .collect();
    serde_json::Value::Array(items).to_string()
}

fn ported(lists: &[(u16, &[MetroTarget])]) -> MetroInspectorClient {
    let lists = lists.iter().map(|(port, targets)| (*port, list(targets))).collect();
    MetroInspectorClient::new(Arc::new(PortedMetroHttp(lists)))
}

/// A fake app side: a marker written through a target lands in the log of the device that runs it.
#[derive(Default)]
struct FakeDevices {
    /// Target id → device that runs it.
    runs_on: HashMap<String, String>,
    logs: Mutex<HashMap<DeviceId, EventSender<trail_base::TrailResult<String>>>>,
    written: Mutex<Vec<String>>,
    opened: AtomicUsize,
}

fn device_id(native: &str) -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, native).unwrap()
}

impl FakeDevices {
    fn new(runs_on: &[(&str, &str)]) -> Arc<Self> {
        let runs_on = runs_on.iter().map(|(target, device)| ((*target).into(), (*device).into())).collect();
        Arc::new(Self { runs_on, ..Self::default() })
    }

    fn written(&self) -> usize {
        self.written.lock().unwrap().len()
    }

    fn opened(&self) -> usize {
        self.opened.load(Ordering::SeqCst)
    }

    fn proof(self: &Arc<Self>, device: &str) -> ReactNativeOwnershipProof {
        let (devices, id) = (self.clone(), device_id(device));
        ReactNativeOwnershipProof::new(id.clone(), move || {
            let (devices, id) = (devices.clone(), id.clone());
            async move {
                devices.opened.fetch_add(1, Ordering::SeqCst);
                let (sender, messages) = event_stream(Buffering::Unbounded);
                devices.logs.lock().unwrap().insert(id, sender.clone());
                Ok(ReactNativeDeviceLog::new(messages, move || {
                    let sender = sender.clone();
                    async move { sender.finish() }
                }))
            }
        })
    }
}

#[async_trait]
impl ReactNativeLogMarking for FakeDevices {
    async fn write_marker(&self, marker: &str, target: &MetroTarget, _: &str) -> bool {
        if !target.capabilities.supports_multiple_debuggers {
            return false;
        }
        self.written.lock().unwrap().push(target.id.clone());
        if let Some(device) = self.runs_on.get(&target.id)
            && let Some(log) = self.logs.lock().unwrap().get(&device_id(device))
        {
            log.send(Ok(format!("[javascript] {marker}")));
        }
        true
    }
}

/// A locator on a clock the test steps.
struct Bench {
    clock: Arc<FakeRuntimeClock>,
    ownership: Arc<ReactNativeTargetOwnership>,
    locator: ReactNativeInspectorLocator,
}

impl Bench {
    fn new(devices: &Arc<FakeDevices>, targets: &[MetroTarget]) -> Self {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let ownership = Arc::new(ReactNativeTargetOwnership::with_timing(
            devices.clone(),
            clock.clone(),
            Duration::from_millis(300),
            vec![Duration::from_millis(50)],
            Duration::from_secs(30),
        ));
        let locator = ReactNativeInspectorLocator::new(ported(&[(8081, targets)]), ownership.clone());
        Self { clock, ownership, locator }
    }

    /// Runs `work`, stepping the clock whenever it sleeps.
    async fn step<T>(&self, work: impl Future<Output = T>) -> T {
        let stepping = async {
            loop {
                self.clock.wait_for_pending_sleeps(1).await;
                for _ in 0..50 {
                    tokio::task::yield_now().await;
                }
                self.clock.advance_by(50_000_000);
                tokio::task::yield_now().await;
            }
        };
        tokio::select! {
            biased;
            value = work => value,
            () = stepping => unreachable!("the clock is stepped until the work ends"),
        }
    }

    async fn locate(
        &self,
        identity: &ReactNativeDeviceIdentity,
        proof: Option<&ReactNativeOwnershipProof>,
    ) -> ReactNativeLocated {
        self.step(self.locator.locate(APP, identity, &[MetroEndpoint::new(8081)], proof)).await
    }
}

fn physical_iphone() -> ReactNativeDeviceIdentity {
    let mut identity = ios("iPhone de Ada");
    identity.alternative_names = vec!["iPhone".into()];
    identity.requires_ownership_proof = true;
    identity
}

fn target_id(located: &ReactNativeLocated) -> Option<&str> {
    located.target.as_ref().map(|target| target.id.as_str())
}

#[tokio::test]
async fn an_app_on_a_second_metro_is_found_there() {
    let other = [target("a-1", "iPhone 17 Pro")];
    let mut example = target("b-1", "iPhone 17 Pro");
    example.app_id = Some("com.example.second".into());
    let locator = ReactNativeInspectorLocator::new(
        ported(&[(8081, &other), (8082, std::slice::from_ref(&example))]),
        Arc::new(ReactNativeTargetOwnership::default()),
    );
    let located = locator
        .locate(
            "com.example.second",
            &ios("iPhone 17 Pro"),
            &[MetroEndpoint::new(8081), MetroEndpoint::new(8082)],
            None,
        )
        .await;
    assert_eq!(located.status.state, ReactNativeInspectionState::Connected);
    assert_eq!(located.status.metro, Some(MetroEndpoint::new(8082)));
    assert_eq!(target_id(&located), Some("b-1"));
}

#[test]
fn the_apps_generic_name_matches_the_physical_iphone() {
    let mut live = target("e6eec2a1c0728aeed47ab6d7d1149deef2732167-1", "iPhone");
    live.title = format!("{APP} (iPhone)");
    let simulator = target("aaa-1", "iPhone 17 Pro");
    let both = [live.clone(), simulator.clone()];
    assert_eq!(match_app(&both, &physical_iphone()), ReactNativeTargetMatch::Matched(live));
    // The Simulator still finds only its own target.
    assert_eq!(match_app(&both, &ios("iPhone 17 Pro")), ReactNativeTargetMatch::Matched(simulator));
}

#[test]
fn other_devices_shape_the_identity() {
    let simulator = DeviceDescriptor::new(DeviceDescriptorInit::new(
        DeviceId::new(DeviceNamespace::IosSimulator, "SIM").unwrap(),
        "iPhone",
        "iOS",
        DeviceObservedState::Started,
        1,
    ))
    .unwrap();
    let mut init = DeviceDescriptorInit::new(
        device_id("00008130"),
        "iPhone Teste",
        "iOS 27.3",
        DeviceObservedState::Started,
        1,
    );
    init.hardware_model = Some("iPhone16,1".into());
    init.physical_connection = Some(
        PhysicalDeviceConnection::new([DeviceTransport::Usb], DeviceTransport::Usb, "iPhone16,1", None, None)
            .unwrap(),
    );
    let other_phone = DeviceDescriptor::new(init).unwrap();
    let identity = physical_iphone().excluding(&[simulator, other_phone]);
    assert_eq!(identity.excluded_names, BTreeSet::from(["iPhone".to_owned(), "iPhone Teste".to_owned()]));
    assert_eq!(identity.contested_names, BTreeSet::from(["iPhone".to_owned()]));
    // The Simulator named "iPhone" keeps its target from the physical iPhone.
    assert_eq!(match_app(&[target("aaa-1", "iPhone")], &identity), ReactNativeTargetMatch::NotFound);
}

#[test]
fn a_simulator_named_iphone_does_not_claim_a_physical_target_by_name() {
    let mut simulator = ios("iPhone");
    simulator.contested_names = BTreeSet::from(["iPhone".to_owned()]);
    assert_eq!(match_app(&[target("bbb-1", "iPhone")], &simulator), ReactNativeTargetMatch::NotFound);
}

#[test]
fn the_title_still_names_the_device() {
    let mut simulator = target("aaa-1", "iPhone Simulator");
    simulator.title = format!("{APP} (iPhone 17 Pro)");
    assert_eq!(
        match_app(std::slice::from_ref(&simulator), &ios("iPhone 17 Pro")),
        ReactNativeTargetMatch::Matched(simulator)
    );
}

#[test]
fn the_generic_name_follows_the_hardware_family() {
    let names = ReactNativeDeviceIdentity::apple_generic_names;
    assert_eq!(names(Some("iPhone18,1")), ["iPhone"]);
    assert_eq!(names(Some("iPad8,3")), ["iPad"]);
    assert_eq!(names(Some("iPod9,1")), ["iPod touch"]);
    assert_eq!(names(None), ["iPhone", "iPad"]);
}

#[tokio::test]
async fn two_iphones_on_one_metro_each_pick_the_target_that_reaches_their_log() {
    let targets = [target("aaa-1", "iPhone"), target("bbb-1", "iPhone")];
    let devices = FakeDevices::new(&[("aaa-1", "A"), ("bbb-1", "B")]);
    let bench = Bench::new(&devices, &targets);
    let on_a = bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await;
    assert_eq!(on_a.status.state, ReactNativeInspectionState::Connected);
    assert_eq!(target_id(&on_a), Some("aaa-1"));
    let on_b = bench.locate(&physical_iphone(), Some(&devices.proof("B"))).await;
    assert_eq!(target_id(&on_b), Some("bbb-1"));

    // Proven once per app instance: the next look opens no log and writes nothing.
    let (opened, writes) = (devices.opened(), devices.written());
    bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await;
    assert_eq!((devices.opened(), devices.written()), (opened, writes));
}

#[tokio::test]
async fn the_only_target_of_another_iphone_is_unproven_until_that_iphone_proves_it() {
    let devices = FakeDevices::new(&[("bbb-1", "B")]);
    let bench = Bench::new(&devices, &[target("bbb-1", "iPhone")]);
    // A marker that never reached A's log proves nothing (A's log may not be flowing yet).
    let located = bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await;
    assert_eq!(located.status.state, ReactNativeInspectionState::AmbiguousTarget);
    assert_eq!(located.target, None);
    // Not challenged again for a while: a status poll does not write every beat.
    let writes = devices.written();
    bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await;
    assert_eq!(devices.written(), writes);

    // Once B proves it, A knows the target is not its own.
    assert_eq!(target_id(&bench.locate(&physical_iphone(), Some(&devices.proof("B"))).await), Some("bbb-1"));
    assert_eq!(
        bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await.status.state,
        ReactNativeInspectionState::TargetNotFound
    );
}

#[tokio::test]
async fn a_single_debugger_target_or_no_proof_stays_ambiguous() {
    let devices = FakeDevices::new(&[("aaa-1", "A")]);
    let bench = Bench::new(&devices, &[exclusive("aaa-1", "iPhone")]);
    let located = bench.locate(&physical_iphone(), Some(&devices.proof("A"))).await;
    assert_eq!(located.status.state, ReactNativeInspectionState::AmbiguousTarget);
    // Asking would take the app from React Native DevTools.
    assert_eq!(devices.written(), 0);

    let without_proof = Bench::new(&devices, &[target("bbb-1", "iPhone")]);
    let located = without_proof.locate(&physical_iphone(), None).await;
    assert_eq!(located.status.state, ReactNativeInspectionState::AmbiguousTarget);
}

#[tokio::test]
async fn the_only_physical_iphone_takes_a_lone_target_that_cannot_be_challenged() {
    let devices = FakeDevices::new(&[]);
    let bench = Bench::new(&devices, &[exclusive("aaa-1", "iPhone")]);
    let mut alone = physical_iphone();
    alone.has_physical_peers = false;
    let located = bench.locate(&alone, None).await;
    assert_eq!(target_id(&located), Some("aaa-1"));
    assert_eq!(devices.written(), 0);

    // A target that can prove itself still must: another phone Trail does not know may run it.
    let strangers = FakeDevices::new(&[("bbb-1", "Z")]);
    let open = Bench::new(&strangers, &[target("bbb-1", "iPhone")]);
    let located = open.locate(&alone, Some(&strangers.proof("A"))).await;
    assert_eq!(located.status.state, ReactNativeInspectionState::AmbiguousTarget);
}

#[tokio::test]
async fn a_proof_without_a_logical_device_id_is_not_remembered() {
    let mut bare = target("0-1", "iPhone");
    bare.logical_device_id = None;
    let devices = FakeDevices::new(&[("0-1", "A")]);
    let bench = Bench::new(&devices, std::slice::from_ref(&bare));
    let proof = devices.proof("A");
    let origin = "http://127.0.0.1:8081";
    let candidates = std::slice::from_ref(&bare);
    let owned = ReactNativeOwnershipOutcome::Owned(bare.clone());
    assert_eq!(bench.step(bench.ownership.owner(candidates, &proof, origin)).await, owned);
    let opened = devices.opened();
    assert_eq!(bench.step(bench.ownership.owner(candidates, &proof, origin)).await, owned);
    assert_eq!(devices.opened(), opened + 1);
}
