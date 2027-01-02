//! `/v0/observations` on one connection: the client's messages in, one outbound queue out. Control
//! messages (welcome, pong, errors, refusals) jump the queue; each subscription has a lane of its
//! own, served in turn, so a busy topic cannot starve a quiet one.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};

use futures_util::future::BoxFuture;
use serde::Serialize;
use tokio::sync::{Notify, oneshot};
use tokio::task::AbortHandle;
use trail_api::ProtocolVersion;
use trail_base::{DeviceId, TrailError, TrailErrorCode};
use trail_logging::{LogValue, Logger};
use trail_wire::error_model;

use super::inbound_json::{InboundObject, InboundShapeError};
use super::{
    DaemonObservationVersion, DaemonWireProtocol, ObservationFailure, observation_protocol_failure,
    observation_public_error, validate_observation_identity, wire_json,
};
use crate::infrastructure::MobileDeviceList;
use crate::locking::locked;
use crate::observations::{
    DaemonObservationChannelContext, ObservationClientIdentity, ObservationFlowEvent, ObservationKey,
    ObservationMessage, ObservationOpening, ObservationResume, ObservationSubscriptionCloser,
    ObservationTopicDescriptor, ObservationTopicScope,
};

/// The limits of the observation channel.
pub struct DaemonObservationChannelProtocol;

impl DaemonObservationChannelProtocol {
    /// One client follows several topics of every device and app instance it shows, all on one connection.
    pub const MAXIMUM_SUBSCRIPTIONS: usize = 1_024;
    pub const MAXIMUM_SERVER_MESSAGE_BYTES: usize = 16 * 1_024 * 1_024;
    pub const MAXIMUM_IDENTIFIER_BYTES: usize = 64;
    pub const MAXIMUM_PARAMETERS: usize = 32;
    pub const MAXIMUM_PARAMETER_BYTES: usize = 256;

    pub fn validate(version: ProtocolVersion) -> Result<(), TrailError> {
        DaemonWireProtocol::require_spoken(version, "The observation channel")
    }
}

/// One text message for the connection; `terminal` ends it once written.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonObservationChannelOutbound {
    pub text: String,
    pub terminal: bool,
}

/// A subscription's place in the outbound queue.
pub type DaemonObservationChannelLane = u64;

const LANE_CAPACITY: usize = 1;

#[derive(Default)]
struct LaneState {
    pending: VecDeque<String>,
    closing: bool,
    space_waiter: Option<oneshot::Sender<bool>>,
}

#[derive(Default)]
struct OutboxState {
    control: VecDeque<DaemonObservationChannelOutbound>,
    lanes: HashMap<DaemonObservationChannelLane, LaneState>,
    rotation: VecDeque<DaemonObservationChannelLane>,
    sealed: bool,
    finished: bool,
}

impl OutboxState {
    fn enqueue(&mut self, text: String, lane: DaemonObservationChannelLane) {
        let Some(state) = self.lanes.get_mut(&lane) else { return };
        let was_idle = state.pending.is_empty();
        state.pending.push_back(text);
        if was_idle {
            self.rotation.push_back(lane);
        }
    }

    fn take(&mut self) -> Option<DaemonObservationChannelOutbound> {
        if let Some(message) = self.control.pop_front() {
            return Some(message);
        }
        while let Some(lane) = self.rotation.pop_front() {
            let Some(state) = self.lanes.get_mut(&lane) else { continue };
            let Some(text) = state.pending.pop_front() else { continue };
            if state.pending.is_empty() {
                if state.closing {
                    self.lanes.remove(&lane);
                    return Some(DaemonObservationChannelOutbound { text, terminal: false });
                }
            } else {
                self.rotation.push_back(lane);
            }
            if let Some(waiter) = state.space_waiter.take() {
                // A sender that stopped waiting no longer listens.
                let _ = waiter.send(true);
            }
            return Some(DaemonObservationChannelOutbound { text, terminal: false });
        }
        None
    }

    fn release_waiters(&mut self) {
        for state in self.lanes.values_mut() {
            if let Some(waiter) = state.space_waiter.take() {
                // A sender that stopped waiting no longer listens.
                let _ = waiter.send(false);
            }
        }
        self.lanes.clear();
        self.rotation.clear();
    }
}

/// The connection's one outbound queue, read by the connection's writer.
#[derive(Default)]
pub struct DaemonObservationChannelOutbox {
    state: Mutex<OutboxState>,
    readable: Notify,
}

impl DaemonObservationChannelOutbox {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn open_lane(&self, lane: DaemonObservationChannelLane) {
        let mut state = locked(&self.state);
        if state.sealed || state.finished || state.lanes.contains_key(&lane) {
            return;
        }
        state.lanes.insert(lane, LaneState::default());
    }

    /// Queues `text` on `lane`, waiting while the lane is full; `false` once the lane or the
    /// connection is closing.
    pub async fn send(&self, text: String, lane: DaemonObservationChannelLane) -> bool {
        loop {
            let has_room = {
                let mut state = locked(&self.state);
                if state.sealed || state.finished {
                    return false;
                }
                let Some(lane_state) = state.lanes.get_mut(&lane) else { return false };
                if lane_state.closing {
                    return false;
                }
                if lane_state.pending.len() < LANE_CAPACITY {
                    state.enqueue(text, lane);
                    drop(state);
                    self.readable.notify_one();
                    return true;
                }
                let (sender, receiver) = oneshot::channel();
                lane_state.space_waiter = Some(sender);
                receiver
            };
            if !has_room.await.unwrap_or(false) {
                return false;
            }
        }
    }

    /// Closes `lane`: `final` is its last message; `drop_pending` discards what it had not sent.
    pub fn close_lane(&self, lane: DaemonObservationChannelLane, final_text: Option<String>, drop_pending: bool) {
        let mut state = locked(&self.state);
        let Some(lane_state) = state.lanes.get_mut(&lane) else {
            drop(state);
            if let Some(final_text) = final_text {
                self.send_control(DaemonObservationChannelOutbound { text: final_text, terminal: false });
            }
            return;
        };
        if drop_pending {
            lane_state.pending.clear();
        }
        lane_state.closing = true;
        if let Some(waiter) = lane_state.space_waiter.take() {
            // A sender that stopped waiting no longer listens.
            let _ = waiter.send(false);
        }
        let pending_is_empty = lane_state.pending.is_empty();
        let open = !state.sealed && !state.finished;
        match final_text {
            Some(final_text) if open => state.enqueue(final_text, lane),
            _ if pending_is_empty => {
                state.lanes.remove(&lane);
            }
            _ => {}
        }
        drop(state);
        self.readable.notify_one();
    }

    /// Queues a control message ahead of every lane; a terminal one seals the queue.
    pub fn send_control(&self, message: DaemonObservationChannelOutbound) {
        let mut state = locked(&self.state);
        if state.sealed || state.finished {
            return;
        }
        let terminal = message.terminal;
        state.control.push_back(message);
        if terminal {
            state.sealed = true;
            state.release_waiters();
        }
        drop(state);
        self.readable.notify_one();
    }

    /// The next message to write; `None` once the queue is finished.
    pub async fn next(&self) -> Option<DaemonObservationChannelOutbound> {
        loop {
            let readable = self.readable.notified();
            tokio::pin!(readable);
            readable.as_mut().enable();
            {
                let mut state = locked(&self.state);
                if let Some(message) = state.take() {
                    return Some(message);
                }
                if state.finished {
                    return None;
                }
            }
            readable.await;
        }
    }

    pub fn finish(&self) {
        let mut state = locked(&self.state);
        if state.finished {
            return;
        }
        state.finished = true;
        state.control.clear();
        state.release_waiters();
        drop(state);
        self.readable.notify_one();
    }
}

/// Resolves the device a subscription names.
pub type DaemonObservationDeviceResolver =
    Arc<dyn Fn(String) -> BoxFuture<'static, Result<DeviceId, TrailError>> + Send + Sync>;

#[derive(Serialize)]
struct WelcomeTopic {
    name: String,
    class: &'static str,
    scope: &'static str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WelcomeLimits {
    maximum_subscriptions: usize,
    maximum_message_bytes: usize,
    maximum_server_message_bytes: usize,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct WelcomeMessage {
    #[serde(rename = "type")]
    message_type: &'static str,
    version: DaemonObservationVersion,
    daemon_boot_id: String,
    topics: Vec<WelcomeTopic>,
    limits: WelcomeLimits,
}

#[derive(Serialize)]
struct UnchangedMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    id: &'a str,
    topic: &'a str,
    class: &'static str,
    epoch: &'a str,
    revision: u64,
    unchanged: bool,
}

#[derive(Serialize)]
struct FlowSubscribedMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    id: &'a str,
    topic: &'a str,
    class: &'static str,
    epoch: &'a str,
    offset: u64,
    resync: bool,
}

#[derive(Serialize)]
struct DroppedMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    id: &'a str,
    count: usize,
    reason: &'static str,
}

#[derive(Serialize)]
struct UnsubscribedMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    id: &'a str,
    reason: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<trail_api::TrailError>,
}

#[derive(Serialize)]
struct ErrorMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    id: Option<&'a str>,
    error: trail_api::TrailError,
}

#[derive(Serialize)]
struct PongMessage<'a> {
    #[serde(rename = "type")]
    message_type: &'static str,
    id: &'a str,
}

struct Entry {
    lane: DaemonObservationChannelLane,
    topic: String,
    task: Option<AbortHandle>,
    subscription: Option<ObservationSubscriptionCloser>,
}

struct SessionState {
    client: ObservationClientIdentity,
    entries: HashMap<String, Entry>,
    next_lane: DaemonObservationChannelLane,
    started: bool,
    received_first_message: bool,
    terminal: bool,
}

struct SessionInner {
    outbox: Arc<DaemonObservationChannelOutbox>,
    context: DaemonObservationChannelContext,
    selected_version: ProtocolVersion,
    maximum_message_bytes: usize,
    maximum_server_message_bytes: usize,
    maximum_subscriptions: usize,
    connection_id: String,
    resolve_device: DaemonObservationDeviceResolver,
    logger: Logger,
    forced_client_kind: Option<String>,
    mobile_devices: Option<MobileDeviceList>,
    state: Mutex<SessionState>,
}

/// What a subscribe message asks for, once checked.
struct SubscribeRequest {
    id: String,
    descriptor: ObservationTopicDescriptor,
    device_selector: Option<String>,
    parameters: Vec<(String, String)>,
    resume: Option<ObservationResume>,
}

/// The observation channel of one connection.
#[derive(Clone)]
pub struct DaemonObservationChannelWireSession {
    inner: Arc<SessionInner>,
}

/// The settings of one connection's channel.
pub struct DaemonObservationChannelWireSessionOptions {
    pub context: DaemonObservationChannelContext,
    pub selected_version: ProtocolVersion,
    pub maximum_message_bytes: usize,
    pub maximum_server_message_bytes: usize,
    pub maximum_subscriptions: usize,
    pub connection_id: String,
    pub forced_client_kind: Option<String>,
    pub(crate) mobile_devices: Option<MobileDeviceList>,
    pub resolve_device: DaemonObservationDeviceResolver,
    pub logger: Logger,
}

impl DaemonObservationChannelWireSessionOptions {
    /// Options with the protocol's own limits for the server's messages and subscriptions.
    pub fn new(
        context: DaemonObservationChannelContext,
        selected_version: ProtocolVersion,
        maximum_message_bytes: usize,
        connection_id: String,
        resolve_device: DaemonObservationDeviceResolver,
        logger: Logger,
    ) -> Self {
        Self {
            context,
            selected_version,
            maximum_message_bytes,
            maximum_server_message_bytes: DaemonObservationChannelProtocol::MAXIMUM_SERVER_MESSAGE_BYTES,
            maximum_subscriptions: DaemonObservationChannelProtocol::MAXIMUM_SUBSCRIPTIONS,
            connection_id,
            forced_client_kind: None,
            mobile_devices: None,
            resolve_device,
            logger,
        }
    }
}

impl DaemonObservationChannelWireSession {
    pub fn new(options: DaemonObservationChannelWireSessionOptions) -> Result<Self, TrailError> {
        DaemonObservationChannelProtocol::validate(options.selected_version)?;
        if options.maximum_message_bytes == 0
            || options.maximum_server_message_bytes == 0
            || options.maximum_subscriptions == 0
            || options.connection_id.is_empty()
        {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid observation channel limits."));
        }
        let client = ObservationClientIdentity {
            kind: options.forced_client_kind.clone().unwrap_or_else(|| "unknown".to_owned()),
            instance_id: options.connection_id.clone(),
        };
        Ok(Self {
            inner: Arc::new(SessionInner {
                outbox: Arc::new(DaemonObservationChannelOutbox::new()),
                context: options.context,
                selected_version: options.selected_version,
                maximum_message_bytes: options.maximum_message_bytes,
                maximum_server_message_bytes: options.maximum_server_message_bytes,
                maximum_subscriptions: options.maximum_subscriptions,
                connection_id: options.connection_id,
                resolve_device: options.resolve_device,
                logger: options.logger,
                forced_client_kind: options.forced_client_kind,
                mobile_devices: options.mobile_devices,
                state: Mutex::new(SessionState {
                    client,
                    entries: HashMap::new(),
                    next_lane: 0,
                    started: false,
                    received_first_message: false,
                    terminal: false,
                }),
            }),
        })
    }

    pub fn outbox(&self) -> Arc<DaemonObservationChannelOutbox> {
        self.inner.outbox.clone()
    }

    /// Queues `observe.welcome`.
    pub fn start(&self) {
        let inner = &self.inner;
        {
            let mut state = locked(&inner.state);
            if state.started || state.terminal {
                return;
            }
            state.started = true;
        }
        let welcome = WelcomeMessage {
            message_type: "observe.welcome",
            version: wire_version(inner.selected_version),
            daemon_boot_id: inner.context.daemon_boot_id.clone(),
            topics: inner
                .context
                .registry
                .all()
                .iter()
                .map(|descriptor| WelcomeTopic {
                    name: descriptor.name.clone(),
                    class: descriptor.topic_class.as_str(),
                    scope: descriptor.scope.as_str(),
                })
                .collect(),
            limits: WelcomeLimits {
                maximum_subscriptions: inner.maximum_subscriptions,
                maximum_message_bytes: inner.maximum_message_bytes,
                maximum_server_message_bytes: inner.maximum_server_message_bytes,
            },
        };
        match inner.encode(&welcome) {
            Ok(text) => inner.outbox.send_control(DaemonObservationChannelOutbound { text, terminal: false }),
            Err(failure) => inner.fail(failure),
        }
    }

    pub fn receive_text(&self, text: &str) {
        let inner = &self.inner;
        let is_first = {
            let mut state = locked(&inner.state);
            if state.terminal {
                return;
            }
            let is_first = !state.received_first_message;
            state.received_first_message = true;
            is_first
        };
        if text.len() > inner.maximum_message_bytes {
            inner.fail(observation_protocol_failure("frameSize").into());
            return;
        }
        let read = InboundObject::parse(text).and_then(|object| {
            let message_type = object.required_string("type")?;
            InboundFields::check(&object)?;
            Ok((object, message_type))
        });
        let Ok((object, message_type)) = read else {
            inner.log_unreadable();
            inner.fail(observation_protocol_failure("message").into());
            return;
        };
        match message_type.as_str() {
            "observe.hello" => {
                if !is_first {
                    inner.fail(observation_protocol_failure("hello").into());
                    return;
                }
                match Hello::read(&object) {
                    Ok(hello) => SessionInner::hello(inner, hello),
                    Err(_) => inner.fail(observation_protocol_failure("message").into()),
                }
            }
            "observe.subscribe" => match Subscribe::read(&object) {
                Ok(subscribe) => SessionInner::subscribe(inner, subscribe),
                Err(_) => inner.fail(observation_protocol_failure("message").into()),
            },
            "observe.unsubscribe" | "observe.ping" => {
                let id = object.string("id").ok().flatten();
                let Some(id) = id.filter(|id| is_valid_identifier(id)) else {
                    inner.fail(observation_protocol_failure("id").into());
                    return;
                };
                if message_type == "observe.unsubscribe" {
                    SessionInner::unsubscribe(inner, &id);
                } else {
                    inner.send_control(&PongMessage { message_type: "observe.pong", id: &id });
                }
            }
            _ => inner.fail(observation_protocol_failure("type").into()),
        }
    }

    pub fn receive_binary(&self) {
        let inner = &self.inner;
        if locked(&inner.state).terminal {
            return;
        }
        inner.fail(observation_protocol_failure("binary").into());
    }

    /// The connection is gone: nothing more is queued and every subscription closes.
    pub fn disconnect(&self) {
        let inner = &self.inner;
        locked(&inner.state).terminal = true;
        inner.outbox.finish();
        inner.close_all_subscriptions();
    }
}

/// The fields every client message may carry.
struct InboundFields;

impl InboundFields {
    /// Checks the type of every field the client may send, as one decode of the whole message.
    fn check(object: &InboundObject<'_>) -> Result<(), InboundShapeError> {
        object.string("id")?;
        object.string("topic")?;
        object.string("deviceId")?;
        object.string_map("params")?;
        if let Some(resume) = object.object("resume")? {
            resume.required_string("epoch")?;
            resume.unsigned("revision")?;
            resume.unsigned("offset")?;
        }
        if let Some(version) = object.object("version")? {
            version.required_signed("major")?;
            version.required_signed("minor")?;
        }
        if let Some(client) = object.object("client")? {
            client.string("kind")?;
            client.string("instanceId")?;
            client.string("name")?;
        }
        Ok(())
    }
}

struct Hello {
    version: Option<(i64, i64)>,
    client: Option<(Option<String>, Option<String>)>,
}

impl Hello {
    fn read(object: &InboundObject<'_>) -> Result<Self, InboundShapeError> {
        let version = match object.object("version")? {
            Some(version) => Some((version.required_signed("major")?, version.required_signed("minor")?)),
            None => None,
        };
        let client = match object.object("client")? {
            Some(client) => Some((client.string("kind")?, client.string("instanceId")?)),
            None => None,
        };
        Ok(Self { version, client })
    }
}

struct RequestedResume {
    epoch: String,
    revision: Option<u64>,
    offset: Option<u64>,
}

struct Subscribe {
    id: Option<String>,
    topic: Option<String>,
    device_id: Option<String>,
    params: Option<Vec<(String, String)>>,
    resume: Option<RequestedResume>,
}

impl Subscribe {
    fn read(object: &InboundObject<'_>) -> Result<Self, InboundShapeError> {
        let resume = match object.object("resume")? {
            Some(resume) => Some(RequestedResume {
                epoch: resume.required_string("epoch")?,
                revision: resume.unsigned("revision")?,
                offset: resume.unsigned("offset")?,
            }),
            None => None,
        };
        Ok(Self {
            id: object.string("id")?,
            topic: object.string("topic")?,
            device_id: object.string("deviceId")?,
            params: object.string_map("params")?,
            resume,
        })
    }
}

impl SessionInner {
    fn log_unreadable(&self) {
        self.logger.debug(
            "Observation channel message could not be read",
            &[
                ("connection_id", LogValue::private(&self.connection_id)),
                ("error.type", LogValue::public("DecodingError")),
            ],
        );
    }

    fn hello(inner: &Arc<Self>, hello: Hello) {
        if let Some((major, minor)) = hello.version {
            let (Ok(major), Ok(minor)) = (u16::try_from(major), u16::try_from(minor)) else {
                inner.fail(observation_protocol_failure("version").into());
                return;
            };
            // The upgrade already chose the connection's version; the hello only repeats it.
            if (ProtocolVersion { major, minor }) != inner.selected_version {
                let message = "The observation channel speaks another Trail protocol.";
                inner.fail(TrailError::new(TrailErrorCode::ProtocolMismatch, message).into());
                return;
            }
        }
        let Some((kind, instance_id)) = hello.client else { return };
        if let Some(instance_id) = instance_id {
            if let Err(error) = validate_observation_identity(&instance_id, "client.instanceId") {
                inner.fail(error.into());
                return;
            }
            let mut state = locked(&inner.state);
            let kind = inner.forced_client_kind.clone().or(kind).unwrap_or_else(|| state.client.kind.clone());
            state.client = ObservationClientIdentity { kind, instance_id };
        } else if let Some(kind) = kind {
            let mut state = locked(&inner.state);
            let kind = inner.forced_client_kind.clone().unwrap_or(kind);
            state.client = ObservationClientIdentity { kind, instance_id: state.client.instance_id.clone() };
        }
    }

    fn subscribe(inner: &Arc<Self>, message: Subscribe) {
        let Some(id) = message.id.filter(|id| is_valid_identifier(id)) else {
            inner.fail(observation_protocol_failure("id").into());
            return;
        };
        let entry_count = {
            let state = locked(&inner.state);
            if state.entries.contains_key(&id) { None } else { Some(state.entries.len()) }
        };
        let Some(entry_count) = entry_count else {
            inner.refuse(&id, &subscribe_failure("duplicateId", "The subscription id is already in use."));
            return;
        };
        if entry_count >= inner.maximum_subscriptions {
            inner
                .reject(&id, &subscribe_failure("subscriptionLimit", "The connection reached its subscription limit."));
            return;
        }
        let Some(descriptor) =
            message.topic.as_deref().and_then(|topic| inner.context.registry.descriptor(topic)).cloned()
        else {
            inner.reject(&id, &subscribe_failure("topic", "The observation topic is unknown."));
            return;
        };
        let device_selector = match descriptor.scope {
            ObservationTopicScope::Global => {
                if message.device_id.is_some() {
                    inner.reject(&id, &subscribe_failure("deviceId", "This topic does not take a device."));
                    return;
                }
                None
            }
            ObservationTopicScope::Device => match message.device_id.filter(|selector| !selector.is_empty()) {
                Some(selector) => Some(selector),
                None => {
                    inner.reject(&id, &subscribe_failure("deviceId", "This topic needs a device."));
                    return;
                }
            },
        };
        let parameters = message.params.unwrap_or_default();
        if !are_valid_parameters(&parameters) {
            inner.reject(&id, &subscribe_failure("params", "The topic parameters are invalid."));
            return;
        }
        let resume = match message.resume {
            None => None,
            Some(requested) => match requested.revision.or(requested.offset) {
                Some(position) if !requested.epoch.is_empty() && requested.epoch.len() <= 1_024 => {
                    Some(ObservationResume { epoch: requested.epoch, position })
                }
                _ => {
                    inner.reject(&id, &subscribe_failure("resume", "The resume cursor is invalid."));
                    return;
                }
            },
        };
        Self::open(inner, SubscribeRequest { id, descriptor, device_selector, parameters, resume });
    }

    fn open(inner: &Arc<Self>, request: SubscribeRequest) {
        let mut state = locked(&inner.state);
        state.next_lane = state.next_lane.wrapping_add(1);
        let lane = state.next_lane;
        inner.outbox.open_lane(lane);
        if state.terminal || state.entries.contains_key(&request.id) {
            drop(state);
            inner.outbox.close_lane(lane, None, true);
            return;
        }
        let id = request.id.clone();
        state
            .entries
            .insert(id.clone(), Entry { lane, topic: request.descriptor.name.clone(), task: None, subscription: None });
        let client = state.client.clone();
        let running = inner.clone();
        let task = tokio::spawn(async move { Self::run(&running, request, lane, client).await });
        if let Some(entry) = state.entries.get_mut(&id).filter(|entry| entry.lane == lane) {
            entry.task = Some(task.abort_handle());
        }
    }

    fn unsubscribe(inner: &Arc<Self>, id: &str) {
        let Some(entry) = locked(&inner.state).entries.remove(id) else {
            inner.refuse(
                id,
                &TrailError::new(TrailErrorCode::InvalidArgument, "No live subscription has this id.")
                    .detail("field", "id"),
            );
            return;
        };
        let final_text = match inner.encode(&UnsubscribedMessage {
            message_type: "observe.unsubscribed",
            id,
            reason: "client",
            error: None,
        }) {
            Ok(text) => Some(text),
            Err(failure) => {
                inner.log_unencodable("Observation unsubscribed message could not be encoded", &failure);
                None
            }
        };
        if let Some(task) = &entry.task {
            task.abort();
        }
        inner.outbox.close_lane(entry.lane, final_text, true);
        if let Some(subscription) = &entry.subscription {
            subscription.close();
        }
    }

    async fn run(
        inner: &Arc<Self>,
        request: SubscribeRequest,
        lane: DaemonObservationChannelLane,
        client: ObservationClientIdentity,
    ) {
        let SubscribeRequest { id, descriptor, device_selector, parameters, resume } = request;
        let opened = async {
            let device_id = match device_selector {
                Some(selector) => Some((inner.resolve_device)(selector).await?),
                None => None,
            };
            // A shared revision cannot validate the filtered list of a new connection.
            let resume = if descriptor.name == "devices" && inner.mobile_devices.is_some() { None } else { resume };
            let key = ObservationKey::new(descriptor.name.clone(), device_id, parameters.into_iter().collect());
            let make_feed = descriptor.make_feed.clone();
            let feed_key = key.clone();
            inner
                .context
                .hub
                .subscribe(key, descriptor.topic_class, resume, Box::new(move || make_feed(feed_key, client)))
                .await
        }
        .await;
        let mut subscription = match opened {
            Ok(subscription) => subscription,
            Err(error) => {
                if !inner.is_current(&id, lane) {
                    inner.logger.debug(
                        "Observation subscription open ended after the subscription was gone",
                        &[
                            ("connection_id", LogValue::private(&inner.connection_id)),
                            ("topic", LogValue::private(&descriptor.name)),
                            ("error.type", LogValue::public("TrailError")),
                        ],
                    );
                    return;
                }
                inner.end(&id, lane, "error", Some(observation_public_error(error.into())));
                return;
            }
        };
        {
            let mut state = locked(&inner.state);
            let terminal = state.terminal;
            match state.entries.get_mut(&id).filter(|entry| entry.lane == lane && !terminal) {
                Some(entry) => entry.subscription = Some(subscription.closer()),
                None => {
                    drop(state);
                    subscription.close();
                    return;
                }
            }
        }
        let delivered = Self::forward(inner, &id, lane, &descriptor.name, &mut subscription).await;
        match delivered {
            Ok(Forwarded::Ended) => {}
            Ok(Forwarded::Stopped) => subscription.close(),
            Err(failure) => inner.end(&id, lane, "error", Some(observation_public_error(failure))),
        }
    }

    async fn state_body(&self, topic: &str, body: Vec<u8>) -> Result<Vec<u8>, ObservationFailure> {
        let Some(view) = self.mobile_devices.as_ref().filter(|_| topic == "devices") else { return Ok(body) };
        let failure = |error: serde_json::Error| ObservationFailure::Other(error.to_string());
        let mut list = serde_json::from_slice(&body).map_err(failure)?;
        view.filter(&mut list).await;
        wire_json(&list).map(String::into_bytes).map_err(failure)
    }

    async fn forward(
        inner: &Arc<Self>,
        id: &str,
        lane: DaemonObservationChannelLane,
        topic: &str,
        subscription: &mut crate::observations::ObservationSubscription,
    ) -> Result<Forwarded, ObservationFailure> {
        match subscription.opening.clone() {
            ObservationOpening::Value { epoch, revision, body } => {
                let body = inner.state_body(topic, body).await?;
                let text = compose_subscribed_value(id, topic, &epoch, revision, &body);
                if !inner.deliver(text, id, lane).await? {
                    return Ok(Forwarded::Stopped);
                }
            }
            ObservationOpening::Unchanged { epoch, revision } => {
                let text = inner.encode(&UnchangedMessage {
                    message_type: "observe.subscribed",
                    id,
                    topic,
                    class: "state",
                    epoch: &epoch,
                    revision,
                    unchanged: true,
                })?;
                if !inner.deliver(text, id, lane).await? {
                    return Ok(Forwarded::Stopped);
                }
            }
            ObservationOpening::Position { epoch, offset, replay, resync } => {
                let text = inner.encode(&FlowSubscribedMessage {
                    message_type: "observe.subscribed",
                    id,
                    topic,
                    class: "flow",
                    epoch: &epoch,
                    offset,
                    resync,
                })?;
                if !inner.deliver(text, id, lane).await? {
                    return Ok(Forwarded::Stopped);
                }
                for event in &replay {
                    if !inner.deliver(compose_event(id, event), id, lane).await? {
                        return Ok(Forwarded::Stopped);
                    }
                }
            }
        }
        while let Some(message) = subscription.messages.next().await {
            let text = match message {
                ObservationMessage::State { revision, observed_at_monotonic_nanoseconds, body } => {
                    let body = inner.state_body(topic, body).await?;
                    compose_state(id, revision, observed_at_monotonic_nanoseconds, &body)
                }
                ObservationMessage::Event(event) => compose_event(id, &event),
                ObservationMessage::Dropped { count } => inner.encode(&DroppedMessage {
                    message_type: "observe.dropped",
                    id,
                    count,
                    reason: "subscriberBuffer",
                })?,
                ObservationMessage::Ended { reason, error } => {
                    inner.end(id, lane, reason.as_str(), error);
                    return Ok(Forwarded::Ended);
                }
            };
            if !inner.deliver(text, id, lane).await? {
                return Ok(Forwarded::Stopped);
            }
        }
        Ok(Forwarded::Stopped)
    }

    async fn deliver(
        &self,
        text: String,
        id: &str,
        lane: DaemonObservationChannelLane,
    ) -> Result<bool, ObservationFailure> {
        if text.len() > self.maximum_server_message_bytes {
            return Err(observation_protocol_failure("frameSize").into());
        }
        if !self.is_current(id, lane) {
            return Ok(false);
        }
        Ok(self.outbox.send(text, lane).await)
    }

    fn end(&self, id: &str, lane: DaemonObservationChannelLane, reason: &str, error: Option<TrailError>) {
        let entry = {
            let mut state = locked(&self.state);
            match state.entries.get(id) {
                Some(entry) if entry.lane == lane => state.entries.remove(id),
                _ => None,
            }
        };
        let Some(entry) = entry else { return };
        if let Some(error) = &error {
            self.logger.debug(
                "Observation subscription ended with an error",
                &[
                    ("connection_id", LogValue::private(&self.connection_id)),
                    ("topic", LogValue::private(&entry.topic)),
                    ("error.code", LogValue::public(error.code)),
                ],
            );
        }
        let final_text = match self.encode(&UnsubscribedMessage {
            message_type: "observe.unsubscribed",
            id,
            reason,
            error: error.as_ref().map(|error| error_model(error, id)),
        }) {
            Ok(text) => Some(text),
            Err(failure) => {
                self.log_unencodable("Observation unsubscribed message could not be encoded", &failure);
                None
            }
        };
        self.outbox.close_lane(lane, final_text, false);
        if let Some(subscription) = &entry.subscription {
            subscription.close();
        }
    }

    fn is_current(&self, id: &str, lane: DaemonObservationChannelLane) -> bool {
        let state = locked(&self.state);
        !state.terminal && state.entries.get(id).is_some_and(|entry| entry.lane == lane)
    }

    fn reject(&self, id: &str, error: &TrailError) {
        self.logger.debug(
            "Observation subscribe rejected",
            &[
                ("connection_id", LogValue::private(&self.connection_id)),
                ("error.code", LogValue::public(error.code)),
                ("field", LogValue::private(error.detail_value("field").unwrap_or("unknown"))),
            ],
        );
        self.send_control(&UnsubscribedMessage {
            message_type: "observe.unsubscribed",
            id,
            reason: "error",
            error: Some(error_model(error, id)),
        });
    }

    fn refuse(&self, id: &str, error: &TrailError) {
        self.logger.debug(
            "Observation request refused",
            &[
                ("connection_id", LogValue::private(&self.connection_id)),
                ("error.code", LogValue::public(error.code)),
                ("field", LogValue::private(error.detail_value("field").unwrap_or("unknown"))),
            ],
        );
        self.send_control(&ErrorMessage { message_type: "observe.error", id: Some(id), error: error_model(error, id) });
    }

    /// Ends the connection with `observe.error`: no further message is read or written.
    fn fail(&self, failure: ObservationFailure) {
        let failure = observation_public_error(failure);
        {
            let mut state = locked(&self.state);
            if state.terminal {
                return;
            }
            state.terminal = true;
        }
        self.logger.debug(
            "Observation channel ended with a protocol error",
            &[
                ("connection_id", LogValue::private(&self.connection_id)),
                ("error.code", LogValue::public(failure.code)),
            ],
        );
        match self.encode(&ErrorMessage {
            message_type: "observe.error",
            id: None,
            error: error_model(&failure, &self.connection_id),
        }) {
            Ok(text) => self.outbox.send_control(DaemonObservationChannelOutbound { text, terminal: true }),
            Err(encoding) => {
                self.log_unencodable("Observation error message could not be encoded", &encoding);
                self.outbox.finish();
            }
        }
        self.close_all_subscriptions();
    }

    fn close_all_subscriptions(&self) {
        let closing: Vec<Entry> = locked(&self.state).entries.drain().map(|(_, entry)| entry).collect();
        for entry in &closing {
            if let Some(task) = &entry.task {
                task.abort();
            }
        }
        for entry in &closing {
            if let Some(subscription) = &entry.subscription {
                subscription.close();
            }
        }
    }

    fn send_control<T: Serialize>(&self, value: &T) {
        match self.encode(value) {
            Ok(text) => self.outbox.send_control(DaemonObservationChannelOutbound { text, terminal: false }),
            Err(failure) => self.fail(failure),
        }
    }

    fn encode<T: Serialize>(&self, value: &T) -> Result<String, ObservationFailure> {
        let text = wire_json(value).map_err(|error| ObservationFailure::Other(error.to_string()))?;
        if text.len() > self.maximum_server_message_bytes {
            return Err(observation_protocol_failure("frameSize").into());
        }
        Ok(text)
    }

    fn log_unencodable(&self, message: &'static str, failure: &ObservationFailure) {
        let failure_type = match failure {
            ObservationFailure::Trail(_) => "TrailError",
            ObservationFailure::Cancelled => "CancellationError",
            ObservationFailure::Other(_) => "EncodingError",
        };
        self.logger.debug(
            message,
            &[("connection_id", LogValue::private(&self.connection_id)), ("error", LogValue::public(failure_type))],
        );
    }
}

enum Forwarded {
    /// The subscription ended on its own and was already closed.
    Ended,
    /// The connection or the client stopped it; the subscription still needs closing.
    Stopped,
}

fn subscribe_failure(field: &str, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
}

fn wire_version(version: ProtocolVersion) -> DaemonObservationVersion {
    DaemonObservationVersion { major: i64::from(version.major), minor: i64::from(version.minor) }
}

fn compose(head: String, body: &[u8]) -> String {
    let mut data = head.into_bytes();
    data.reserve(body.len() + 1);
    data.extend_from_slice(body);
    data.push(b'}');
    String::from_utf8(data).unwrap_or_else(|error| String::from_utf8_lossy(error.as_bytes()).into_owned())
}

fn compose_subscribed_value(id: &str, topic: &str, epoch: &str, revision: u64, body: &[u8]) -> String {
    compose(
        format!(
            "{{\"type\":\"observe.subscribed\",\"id\":{},\"topic\":{},\"class\":\"state\",\"epoch\":{},\"revision\":{revision},\"value\":",
            json_text(id),
            json_text(topic),
            json_text(epoch),
        ),
        body,
    )
}

fn compose_state(id: &str, revision: u64, observed_at: u64, body: &[u8]) -> String {
    compose(
        format!(
            "{{\"type\":\"observe.state\",\"id\":{},\"revision\":{revision},\"observedAtMonotonicNanoseconds\":{observed_at},\"value\":",
            json_text(id),
        ),
        body,
    )
}

fn compose_event(id: &str, event: &ObservationFlowEvent) -> String {
    compose(
        format!("{{\"type\":\"observe.event\",\"id\":{},\"offset\":{},\"event\":", json_text(id), event.offset),
        &event.body,
    )
}

/// `value` as a JSON string: quote, backslash and control characters escaped, nothing else.
pub fn json_text(value: &str) -> String {
    let mut result = String::with_capacity(value.len() + 2);
    result.push('"');
    for character in value.chars() {
        match character {
            '"' => result.push_str("\\\""),
            '\\' => result.push_str("\\\\"),
            '\n' => result.push_str("\\n"),
            '\r' => result.push_str("\\r"),
            '\t' => result.push_str("\\t"),
            control if u32::from(control) < 0x20 => result.push_str(&format!("\\u{:04x}", u32::from(control))),
            other => result.push(other),
        }
    }
    result.push('"');
    result
}

pub fn is_valid_identifier(id: &str) -> bool {
    (1..=DaemonObservationChannelProtocol::MAXIMUM_IDENTIFIER_BYTES).contains(&id.len())
}

pub fn are_valid_parameters(parameters: &[(String, String)]) -> bool {
    if parameters.len() > DaemonObservationChannelProtocol::MAXIMUM_PARAMETERS {
        return false;
    }
    let limit = DaemonObservationChannelProtocol::MAXIMUM_PARAMETER_BYTES;
    parameters.iter().all(|(key, value)| !key.is_empty() && key.len() <= limit && value.len() <= limit)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_composed_message_keeps_the_encoded_body_bytes_untouched() {
        let body = br#"{"b":1,"a":[true,null]}"#;
        let text = compose(format!(r#"{{"type":"observe.state","id":{},"value":"#, json_text("q\"\n")), body);
        assert_eq!(text, r#"{"type":"observe.state","id":"q\"\n","value":{"b":1,"a":[true,null]}}"#);
        let object: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(object["id"], "q\"\n");
    }
}
