//! `trail rn`, and the origin line of a JavaScript capture.

use crate::support;

use async_trait::async_trait;
use support::{Harness, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::TrailClientResult;
use trail_client_models::{
    NetworkTrafficInspector, NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficState,
    ReactNativeInspectionState, ReactNativeStatus, ReactNativeStatusTarget, ReactNativeTargetCapabilities,
    ResponseMetadata, TrailProtocolVersion,
};

struct Fake {
    harness: Harness,
    status: ReactNativeInspectionState,
    traffic: Option<NetworkTrafficState>,
}

fn fake(status: ReactNativeInspectionState) -> Fake {
    Fake { harness: Harness::new(), status, traffic: None }
}

fn metadata(correlation_id: &str) -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: correlation_id.to_owned() }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn react_native_status(&self, device_id: &str, application_id: &str) -> TrailClientResult<ReactNativeStatus> {
        self.harness.record(format!("rn:{device_id}:{application_id}"));
        let connected = self.status == ReactNativeInspectionState::Connected;
        Ok(ReactNativeStatus {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
            state: self.status,
            metro: connected.then(|| "127.0.0.1:8081".to_owned()),
            target: connected.then(|| ReactNativeStatusTarget {
                id: "4a97-1".to_owned(),
                device_name: Some("iPhone 17 Pro".to_owned()),
                capabilities: ReactNativeTargetCapabilities {
                    supports_multiple_debuggers: true,
                    native_page_reloads: true,
                },
                react_native_version: Some("0.86.0".to_owned()),
            }),
            metadata: metadata("corr-rn"),
        })
    }

    async fn reconnect_react_native(
        &self,
        device_id: &str,
        application_id: &str,
    ) -> TrailClientResult<ReactNativeStatus> {
        self.harness.record(format!("connect:{device_id}:{application_id}"));
        Ok(ReactNativeStatus {
            device_id: device_id.to_owned(),
            application_id: application_id.to_owned(),
            state: ReactNativeInspectionState::Connected,
            metro: Some("127.0.0.1:8082".to_owned()),
            target: None,
            metadata: metadata("corr-rn-connect"),
        })
    }

    async fn network_traffic_state(&self, _device_id: &str) -> TrailClientResult<NetworkTrafficState> {
        Ok(self.traffic.clone().expect("a traffic state"))
    }
}

const STATUS: [&str; 6] = ["rn", "status", "--device", "ios:sample", "--app", "com.example.app"];

#[tokio::test]
async fn rn_status_forwards_the_device_and_app_and_states_the_metro_it_reads_from() {
    let fake = fake(ReactNativeInspectionState::Connected);
    assert_eq!(run(&fake, &STATUS).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["rn:ios:sample:com.example.app"]);
    let output = fake.harness.output();
    assert!(output.contains("React Native 0.86.0, JavaScript readable through Metro at 127.0.0.1:8081"), "{output}");
    assert!(output.contains("Target: 4a97-1 (iPhone 17 Pro)"), "{output}");
}

#[tokio::test]
async fn rn_status_json_emits_the_state_for_agents() {
    let fake = fake(ReactNativeInspectionState::NoMetro);
    let mut arguments = STATUS.to_vec();
    arguments.push("--json");
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], "rn.status");
    assert_eq!(envelope["data"]["state"], "noMetro");
    assert_eq!(envelope["data"]["applicationId"], "com.example.app");
}

#[tokio::test]
async fn rn_status_says_another_debugger_took_the_app_and_how_to_read_it_again() {
    let fake = fake(ReactNativeInspectionState::Displaced);
    assert_eq!(run(&fake, &STATUS).await, 0, "{}", fake.harness.errors());
    let output = fake.harness.output();
    assert!(output.contains("another debugger (React Native DevTools) took the app"), "{output}");
    assert!(output.contains("trail rn connect --app com.example.app"), "{output}");
}

#[tokio::test]
async fn rn_connect_forwards_the_device_and_app_and_reports_the_state_after() {
    let fake = fake(ReactNativeInspectionState::Displaced);
    let arguments = ["rn", "connect", "--device", "ios:sample", "--app", "com.example.app"];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.harness.calls(), ["connect:ios:sample:com.example.app"]);
    let output = fake.harness.output();
    assert!(output.contains("JavaScript readable through Metro at 127.0.0.1:8082"), "{output}");
}

#[tokio::test]
async fn a_javascript_capture_always_says_it_comes_from_metro_not_the_proxy() {
    let state = NetworkTrafficState {
        device_id: "ios:sample".to_owned(),
        lifecycle: NetworkTrafficLifecycle::Intercepting,
        traffic_id: None,
        application_id: None,
        session_id: None,
        generation: None,
        proxy: None,
        mechanism: None,
        ca_installed: None,
        requires_relaunch: None,
        verified: None,
        open_connection_count: 0,
        reason: None,
        source: None,
        inspector: None,
        metadata: metadata("c"),
    };
    let javascript = NetworkTrafficState {
        traffic_id: Some("t".to_owned()),
        application_id: Some("com.example.app".to_owned()),
        mechanism: Some("react-native-inspector".to_owned()),
        source: Some(NetworkTrafficSource::Javascript),
        inspector: Some(NetworkTrafficInspector {
            endpoint: "127.0.0.1:8081".to_owned(),
            target_id: "4a97-1".to_owned(),
            react_native_version: Some("0.86.0".to_owned()),
        }),
        ..state.clone()
    };
    let debug = NetworkTrafficState {
        source: Some(NetworkTrafficSource::Debug),
        mechanism: Some("ios-http-archive".to_owned()),
        ..state.clone()
    };
    let proxy = NetworkTrafficState {
        proxy: Some("127.0.0.1:19421".to_owned()),
        source: Some(NetworkTrafficSource::Proxy),
        ..state
    };
    for (traffic, line) in [
        (javascript, "\nSource: JavaScript via Metro (127.0.0.1:8081, React Native 0.86.0); no proxy.\n"),
        (debug, "\nSource: HTTP requests recorded by iOS, read-only. Trail discards the ones of other apps unread.\n"),
        (proxy, "\nSource: proxy (127.0.0.1:19421).\n"),
    ] {
        let fake = Fake { traffic: Some(traffic), ..fake(ReactNativeInspectionState::Connected) };
        let arguments = ["network", "traffic", "status", "--device", "ios:sample"];
        assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
        let output = fake.harness.output();
        assert!(output.ends_with(line), "{output}");
    }
}
