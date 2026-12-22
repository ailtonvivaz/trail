//! `get_network_proxy` and `set_network_proxy`.

use std::sync::Arc;

use async_trait::async_trait;
use serde_json::{Value, json};
use trail_client::TrailClientResult;
use trail_client_models::*;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::schema::DIALECT;

use crate::daemon::{metadata, model, tool};
use crate::more_support::{Log, Session, branches};

const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";
const ENVIRONMENT_DEVICE: &str = "ios-simulator:environment";
const APPLICATION: &str = "com.example.app";
const TRAFFIC: &str = "traffic-mcp-proxy";
const CERTIFICATE: &str = "/private/tmp/trail-ca.pem";
const TOOLS: [&str; 2] = ["get_network_proxy", "set_network_proxy"];

#[derive(Debug, Clone, PartialEq)]
enum Invocation {
    Configure(String, NetworkProxyConfiguration),
    Clear(String),
    Probe(String, String, String),
}

#[derive(Default)]
struct Client {
    log: Log<Invocation>,
}

#[async_trait]
impl TrailMcpClient for Client {
    async fn configure_network_proxy(
        &self,
        device_id: &str,
        configuration: &NetworkProxyConfiguration,
    ) -> TrailClientResult<NetworkProxyConfigurationResult> {
        self.log.push(Invocation::Configure(device_id.into(), configuration.clone()));
        Ok(model(json!({
            "deviceId": DEVICE,
            "sessionId": "session-proxy",
            "generation": 3,
            "proxy": "127.0.0.1:19421",
            "mechanism": "trail-hooks",
            "caInstalled": true,
            "requiresRelaunch": false,
            "metadata": metadata(),
        })))
    }

    async fn clear_network_proxy(&self, device_id: &str) -> TrailClientResult<NetworkProxyClearResult> {
        self.log.push(Invocation::Clear(device_id.into()));
        Ok(model(json!({
            "deviceId": DEVICE,
            "sessionId": "session-proxy",
            "generation": 4,
            "cleared": true,
            "metadata": metadata(),
        })))
    }

    async fn probe_network_proxy(
        &self,
        device_id: &str,
        traffic_id: &str,
        application_id: &str,
    ) -> TrailClientResult<NetworkProxyProbeResult> {
        self.log.push(Invocation::Probe(device_id.into(), traffic_id.into(), application_id.into()));
        Ok(model(json!({
            "deviceId": DEVICE,
            "sessionId": "session-proxy",
            "generation": 3,
            "verified": true,
            "trafficId": TRAFFIC,
            "processId": 42,
            "reason": "Proxy traffic observed.",
            "metadata": metadata(),
        })))
    }
}

fn configuration(host: &str) -> NetworkProxyConfiguration {
    NetworkProxyConfiguration::new(host, 19_421, Some(CERTIFICATE.to_owned()), TRAFFIC, APPLICATION).unwrap()
}

fn configuration_arguments() -> Value {
    json!({
        "port": 19_421,
        "caCertificatePath": CERTIFICATE,
        "trafficId": TRAFFIC,
        "applicationId": APPLICATION,
    })
}

#[tokio::test]
async fn each_network_proxy_operation_dispatches_once_and_matches_the_output_schema() {
    let mut hosted = configuration_arguments();
    hosted["host"] = json!("10.0.2.2");
    let cases = [
        (
            json!({ "operation": "configure", "deviceId": DEVICE, "configuration": hosted }),
            "proxy",
            json!("127.0.0.1:19421"),
            Invocation::Configure(DEVICE.into(), configuration("10.0.2.2")),
        ),
        (
            json!({ "operation": "clear", "deviceId": DEVICE }),
            "cleared",
            json!(true),
            Invocation::Clear(DEVICE.into()),
        ),
        (
            json!({ "operation": "probe", "deviceId": DEVICE, "trafficId": TRAFFIC, "applicationId": APPLICATION }),
            "verified",
            json!(true),
            Invocation::Probe(DEVICE.into(), TRAFFIC.into(), APPLICATION.into()),
        ),
    ];
    for (arguments, key, value, invocation) in cases {
        let client = Arc::new(Client::default());
        let mut session = Session::start(client.clone(), None).await;
        let result = session.routed(&TOOLS, arguments).await;
        assert_eq!(result.output()[key], value);
        assert_eq!(client.log.entries(), [invocation]);
    }
}

#[tokio::test]
async fn configure_defaults_the_host_and_preserves_the_domain_certificate_path() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), Some(ENVIRONMENT_DEVICE)).await;
    let arguments = json!({ "operation": "configure", "configuration": configuration_arguments() });
    session.routed(&TOOLS, arguments).await.output();
    assert_eq!(
        client.log.entries(),
        [Invocation::Configure(ENVIRONMENT_DEVICE.into(), configuration("127.0.0.1"))]
    );
}

#[tokio::test]
async fn an_omitted_device_uses_the_daemon_automatic_selector_without_preflight() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    session.routed(&TOOLS, json!({ "operation": "clear" })).await.output();
    assert_eq!(client.log.entries(), [Invocation::Clear("@started".into())]);
}

#[tokio::test]
async fn rejects_unknown_operations_and_fields_before_dispatch() {
    let client = Arc::new(Client::default());
    let mut session = Session::start(client.clone(), None).await;
    for arguments in [
        json!({ "operation": "inspect" }),
        json!({ "operation": "clear", "token": "must-not-pass" }),
        json!({
            "operation": "configure",
            "configuration": {
                "port": 19_421, "trafficId": TRAFFIC, "applicationId": APPLICATION, "token": "must-not-pass",
            },
        }),
        json!({ "operation": "clear", "trafficId": TRAFFIC }),
    ] {
        let result = session.routed(&TOOLS, arguments.clone()).await;
        assert!(result.is_error(), "{arguments}");
    }
    assert_eq!(client.log.entries(), []);
}

#[test]
fn advertises_closed_variants_an_exact_result_union_and_conservative_annotations() {
    let published = TOOLS.map(tool);
    let inputs: Vec<Value> = published.iter().flat_map(|one| branches(&one.input_schema)).collect();
    assert_eq!(inputs.len(), 3);
    assert!(inputs.iter().all(|input| input["additionalProperties"] == false));
    let configure = inputs.iter().find(|input| input["properties"].get("configuration").is_some()).unwrap();
    let configuration = &configure["properties"]["configuration"];
    assert_eq!(configuration["additionalProperties"], false);
    assert!(configuration["properties"].get("caCertificatePath").is_some());
    let outputs: Vec<Value> = published.iter().map(|one| one.output_schema.clone().unwrap()).collect();
    assert!(published.iter().all(|one| one.input_schema["$schema"] == DIALECT));
    assert!(outputs.iter().all(|output| output["$schema"] == DIALECT));
    let results: Vec<Value> = outputs.iter().flat_map(branches).collect();
    assert_eq!(results.len(), 3);
    assert!(results.iter().all(|result| result["additionalProperties"] == false));
}
