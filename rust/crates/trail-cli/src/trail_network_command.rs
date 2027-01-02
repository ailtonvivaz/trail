use async_trait::async_trait;
use futures_util::StreamExt;
use serde_json::json;
use trail_args::{Arg, arguments};
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_client_models::{
    NetworkEvent, NetworkEventKind, NetworkEventStreamEvent, NetworkEventStreamOpened, NetworkProxyConfiguration,
    NetworkTrafficLifecycle, NetworkTrafficSource, NetworkTrafficState, ToolCapabilityId, ToolCapabilityStatus,
};

use crate::environment::CommandEnvironment;
use crate::trail_command_output::{encoded, line};
use crate::*;

pub struct NetworkCommand;

impl NetworkCommand {
    pub fn command() -> Command {
        Command::new("network")
            .about("Configure and inspect Network hooks for an application.")
            .subcommand(NetworkConfigureCommand::command())
            .subcommand(NetworkClearCommand::command())
            .subcommand(NetworkProbeCommand::command())
            .subcommand(NetworkEventsCommand::command())
            .subcommand(NetworkTrafficCommand::command())
            .subcommand(NetworkFlowsCommand::command())
            .subcommand(NetworkBodyCommand::command())
            .subcommand(NetworkHARCommand::command())
            .subcommand(NetworkConditionCommand::command())
    }
}

pub struct NetworkTrafficCommand;

impl NetworkTrafficCommand {
    pub fn command() -> Command {
        Command::new("traffic")
            .about("Manage the long-lived Network traffic lifecycle.")
            .subcommand(NetworkTrafficStartCommand::command())
            .subcommand(NetworkTrafficStatusCommand::command())
            .subcommand(NetworkTrafficStopCommand::command())
    }
}

arguments! {
    pub struct NetworkTrafficStartCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        app: String = Arg::option().help("Application bundle identifier whose traffic is captured."),
        traffic: Option<String> = Arg::option().help("Optional stable traffic identity. Generated when omitted."),
        relaunch: bool = Arg::flag().help("Relaunch the app when the traffic needs it to attach, then wait until it intercepts."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStartCommand {
    pub fn command() -> Command {
        Command::new("start")
            .about("Start or reattach Network traffic for one application.")
            .discussion("The source is automatic: a React Native app in Debug is read through Metro. On an iPhone or iPad it reads the HTTP requests of an app signed for development. Trail asks iOS to record only that app; if requests of other apps still come, Trail discards them unread, before anything is saved, shown or logged. App Store and TestFlight builds can't be read.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkTrafficStatusCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStatusCommand {
    pub fn command() -> Command {
        Command::new("status").about("Read the live Network traffic state for one device.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkTrafficStopCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkTrafficStopCommand {
    pub fn command() -> Command {
        Command::new("stop").about("Stop Network traffic and release its device Session.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkEventsCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        traffic: String = Arg::option().help("Traffic identity whose events are followed."),
        json: bool = Arg::flag().help("Emit event envelopes as NDJSON."),
    }
}

impl NetworkEventsCommand {
    pub fn command() -> Command {
        Command::new("events")
            .about("Follow Network events for one configured traffic: the retained ones first, then live.")
            .parses::<Self>()
    }
}

arguments! {
    pub struct NetworkConfigureCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        host: String = Arg::option().help("Proxy host visible from the application.").default_value("127.0.0.1"),
        port: i64 = Arg::option().help("Proxy TCP port."),
        ca_cert: Option<String> = Arg::option().help("Optional CA certificate path to install."),
        traffic: String = Arg::option().help("Traffic identity used to correlate hook events."),
        app: String = Arg::option().help("Application bundle identifier allowed to load the hook."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkConfigureCommand {
    pub fn command() -> Command {
        Command::new("configure").about("Configure proxy injection for an application on one device.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkClearCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkClearCommand {
    pub fn command() -> Command {
        Command::new("clear").about("Disable Network proxy injection on one device.").parses::<Self>()
    }
}

arguments! {
    pub struct NetworkProbeCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        traffic: String = Arg::option().help("Expected traffic identity."),
        app: String = Arg::option().help("Expected application bundle identifier."),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl NetworkProbeCommand {
    pub fn command() -> Command {
        Command::new("probe").about("Verify that Network hooks are active in an application process.").parses::<Self>()
    }
}

fn network_traffic_description(state: &NetworkTrafficState) -> String {
    let reason = state.reason.as_ref().map(|reason| format!(" Reason: {reason}.")).unwrap_or_default();
    if state.lifecycle == NetworkTrafficLifecycle::Off {
        return format!("Network traffic is off for {}.{reason}", state.device_id);
    }
    let traffic = state.traffic_id.as_deref().unwrap_or("pending");
    let application = state.application_id.as_deref().unwrap_or("unknown application");
    let connections = match state.open_connection_count {
        1 => "1 open connection".to_owned(),
        count => format!("{count} open connections"),
    };
    format!(
        "Network traffic {traffic} is {} for {application} on {} ({connections}).{reason}\nSource: {}",
        state.lifecycle.as_str(),
        state.device_id,
        network_traffic_source_description(state)
    )
}

/// The origin is always stated, so nobody mistakes JavaScript traffic for the proxy capture.
pub(crate) fn network_traffic_source_description(state: &NetworkTrafficState) -> String {
    match state.source {
        Some(NetworkTrafficSource::Javascript) => {
            let endpoint = state.inspector.as_ref().map_or("Metro", |inspector| inspector.endpoint.as_str());
            let version = state
                .inspector
                .as_ref()
                .and_then(|inspector| inspector.react_native_version.as_ref())
                .map(|version| format!(", React Native {version}"))
                .unwrap_or_default();
            format!("JavaScript via Metro ({endpoint}{version}); no proxy.")
        }
        Some(NetworkTrafficSource::Debug) if state.mechanism.as_deref() == Some("ios-http-archive") => {
            "HTTP requests recorded by iOS, read-only. Trail discards the ones of other apps unread.".to_owned()
        }
        Some(NetworkTrafficSource::Debug) => {
            let status = match (state.lifecycle, state.verified) {
                (NetworkTrafficLifecycle::Intercepting, Some(false)) => " Waiting for the first HTTP response.",
                _ => "",
            };
            format!("Android debugger (platform HttpURLConnection only, up to 128 KiB per body).{status}")
        }
        Some(NetworkTrafficSource::Instance) => "app instance (partial HTTP traffic).".into(),
        Some(NetworkTrafficSource::Proxy) | None => {
            let proxy = state.proxy.as_ref().map(|proxy| format!(" ({proxy})")).unwrap_or_default();
            format!("proxy{proxy}.")
        }
    }
}

/// Said before the start: the person decides knowing it.
const IOS_RECORDING_SCOPE: &str = "without Metro, iOS records this app's HTTP requests. Trail asks it for this app only; requests of other apps that still come are discarded unread, before anything is saved, shown or logged.";

/// Whether the traffic of `device` may come from iOS's own recording. A device that does not answer is left to the
/// start, which says what is wrong with it.
async fn records_with_ios(environment: &dyn CommandEnvironment, device: &str) -> bool {
    environment.tool_capabilities(device).await.is_ok_and(|report| {
        report.device_id.starts_with("ios-device:")
            && report.capabilities.iter().any(|capability| {
                capability.capability_id == ToolCapabilityId::Network
                    && capability.operations.iter().any(|operation| {
                        operation.operation_id == "inspect" && operation.status == ToolCapabilityStatus::Ready
                    })
            })
    })
}

#[async_trait]
impl TrailRun for NetworkTrafficStartCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.traffic.start";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            if records_with_ios(environment, &selected).await {
                output.diagnostic("ios_http_scope", IOS_RECORDING_SCOPE);
            }
            let state =
                environment.start_network_traffic(&selected, &self.app, self.traffic.as_deref(), self.relaunch).await?;
            output.success(COMMAND, &state, self.json, &network_traffic_description(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkTrafficStatusCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.traffic.status";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let state = environment.network_traffic_state(&selected).await?;
            output.success(COMMAND, &state, self.json, &network_traffic_description(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkTrafficStopCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.traffic.stop";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let state = environment.stop_network_traffic(&selected).await?;
            output.success(COMMAND, &state, self.json, &network_traffic_description(&state))
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

fn validated_network_traffic_id(value: &str) -> Result<&str, TrailClientError> {
    if value.is_empty() || value.len() > 255 || value != value.trim() {
        return Err(field_error(
            TrailClientErrorCode::InvalidArgument,
            "The Network traffic ID is invalid.",
            "field",
            "trafficId",
        ));
    }
    Ok(value)
}

fn network_opened_text(opened: &NetworkEventStreamOpened, json: bool) -> Operation<String> {
    Ok(if json {
        line(&json!({"type": "network.events.opened", "data": encoded(opened)?}))
    } else {
        format!(
            "Network events opened for {} (traffic {}, stream {}).\n",
            opened.device_id, opened.traffic_id, opened.stream_id
        )
    })
}

fn network_event_description(event: &NetworkEvent) -> String {
    let flow = &event.flow_id;
    match event.kind {
        NetworkEventKind::Request => format!(
            "request flow={flow} method={} url={}",
            event.method.as_deref().unwrap_or("-"),
            event.url.as_deref().unwrap_or("-")
        ),
        NetworkEventKind::Response => {
            let status = event.status.map_or_else(|| "-".to_owned(), |status| status.to_string());
            format!("response flow={flow} status={status}")
        }
        NetworkEventKind::Timing => {
            let total = event
                .timing
                .as_ref()
                .and_then(|timing| timing.total_milliseconds)
                .map_or_else(|| "-".to_owned(), swift_double);
            format!("timing flow={flow} totalMilliseconds={total}")
        }
        NetworkEventKind::Error => format!(
            "error flow={flow} stage={} message={}",
            event.failure_stage.map_or("unknown", |stage| stage.as_str()),
            event.error_message.as_deref().unwrap_or("-")
        ),
    }
}

fn network_event_text(event: &NetworkEventStreamEvent, json: bool) -> Operation<String> {
    Ok(match event {
        NetworkEventStreamEvent::Event { sequence, network_event } => {
            if json {
                line(&json!({
                    "type": "network.events.event",
                    "sequence": sequence,
                    "data": encoded(network_event)?,
                }))
            } else {
                format!("{}\n", network_event_description(network_event))
            }
        }
        NetworkEventStreamEvent::Dropped { sequence, count } => {
            if json {
                line(&json!({"type": "network.events.dropped", "sequence": sequence, "data": {"count": count}}))
            } else {
                format!("Network events dropped: {count}.\n")
            }
        }
        NetworkEventStreamEvent::Closed { sequence, reason } => {
            if json {
                line(&json!({
                    "type": "network.events.closed",
                    "sequence": sequence,
                    "data": {"reason": encoded(reason)?},
                }))
            } else {
                format!("Network events closed: {}.\n", reason.as_str())
            }
        }
    })
}

async fn follow_network_events(
    device_id: &str,
    traffic_id: &str,
    json: bool,
    environment: &dyn CommandEnvironment,
    output: &TrailCommandOutput<'_>,
) -> Operation {
    let mut stream = environment.open_network_events(device_id, traffic_id).await?;
    let events = &mut stream.events;
    let closer = &stream.closer;
    let opened = &stream.opened;
    let outcome: Operation = async {
        environment.write_stream_output(&network_opened_text(opened, json)?)?;
        let consume = async {
            while let Some(event) = events.next().await {
                let event = event?;
                environment.write_stream_output(&network_event_text(&event, json)?)?;
                if matches!(event, NetworkEventStreamEvent::Closed { .. }) {
                    return Operation::Ok(());
                }
            }
            let mut error = TrailClientError::new(
                TrailClientErrorCode::DaemonUnavailable,
                "Network live events ended without a terminal event.",
            );
            error.retryable = true;
            Err(CommandError::from(error))
        };
        tokio::pin!(consume);
        tokio::select! {
            biased;
            finished = &mut consume => {
                finished?;
                return closer.close().await.map_err(CommandError::from);
            }
            () = environment.wait_for_interrupt() => {}
        }
        // The events keep being read while the stream is closed.
        let close = async { closer.close().await.map_err(CommandError::from) };
        tokio::pin!(close);
        tokio::select! {
            biased;
            closed = &mut close => closed,
            finished = &mut consume => {
                finished?;
                close.await
            }
        }
    }
    .await;
    if outcome.is_err()
        && let Err(error) = closer.close().await
    {
        output.cleanup_failure(&error, "Network event stream close");
    }
    outcome
}

#[async_trait]
impl TrailRun for NetworkEventsCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.events";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let traffic = validated_network_traffic_id(&self.traffic)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            follow_network_events(&selected, traffic, self.json, environment, &output).await
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkConfigureCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.configure";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let configuration = NetworkProxyConfiguration::new(
                self.host.clone(),
                self.port,
                self.ca_cert.clone(),
                self.traffic.clone(),
                self.app.clone(),
            )?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.configure_network_proxy(&selected, configuration).await?;
            let relaunch = if result.requires_relaunch { "Relaunch the application to activate it." } else { "" };
            let human = format!("Network proxy {} configured via {}. {relaunch}", result.proxy, result.mechanism);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkClearCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.clear";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.clear_network_proxy(&selected).await?;
            let human = format!("Network proxy injection cleared for {}.", result.device_id);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for NetworkProbeCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        const COMMAND: &str = "network.probe";
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.probe_network_proxy(&selected, &self.traffic, &self.app).await?;
            let state = if result.verified { "active" } else { "inactive" };
            let detail = result.reason.as_ref().map(|reason| format!(" ({reason})")).unwrap_or_default();
            let human = format!("Network hooks are {state} for {}{detail}.", result.device_id);
            output.success(COMMAND, &result, self.json, &human)
        }
        .await;
        output.finish(COMMAND, self.json, outcome)
    }
}
