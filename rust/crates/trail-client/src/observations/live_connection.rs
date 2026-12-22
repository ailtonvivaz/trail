//! One shared WebSocket to `/v0/observations` that multiplexes every observation of a
//! [`crate::TrailClient`].
//!
//! The socket opens with the first subscription and closes when the last one leaves. When it fails,
//! every stream is told it is stale and the connection is retried with backoff, re-resolving the
//! endpoint through the client (the daemon may have restarted) and resubscribing with each
//! subscription's cursor. One driver task owns the socket and the subscriptions while there are any.

use std::collections::BTreeMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard};
use std::task::{Context, Poll};
use std::time::Duration;

use futures_util::future::BoxFuture;
use serde::de::IgnoredAny;
use serde::{Deserialize, Deserializer, Serialize};
use serde_json::Value;
use tokio::sync::mpsc;
use trail_api::{
    ClientKind, ObserveClientInfo, ObserveHello, ObserveResume, ObserveSubscribe, ObserveUnsubscribe, ObserveVersion,
    ProtocolVersion,
};
use trail_base::{ContinuousRuntimeClock, RetryBackoff, SharedClock, monotonic_deadline};
use trail_logging::{Area, LogValue, Logger};

use super::mailbox::Mailbox;
use super::socket::{MAXIMUM_SERVER_MESSAGE_BYTES, ObservationSocket, ObservationSocketFactory};
use super::socket::{ObservationSocketMessage, SystemObservationSocketFactory};
use super::topic::{TrailObservationPayloadKey, TrailObservationTopic, TrailObserved, decoding_error};
use crate::identity::TrailClientIdentity;
use crate::lifecycle::CLIENT_BUILD_REPLACED_REASON;
use crate::{DaemonEndpoint, TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "live-connection");

const PATH: &str = "/v0/observations";
const INITIAL_BACKOFF: Duration = Duration::from_millis(100);
const MAXIMUM_BACKOFF: Duration = Duration::from_secs(5);
/// Share of each delay drawn at random and taken off it.
const JITTER: f64 = 0.5;
/// A connection that stayed up this long counts as stable even if no subscription message came.
const STABLE_AFTER: Duration = Duration::from_secs(5);

pub struct ObservationOpening {
    pub socket: Arc<dyn ObservationSocket>,
    pub endpoint: DaemonEndpoint,
}

/// Opens a socket on the given path through the given factory, resolving the daemon endpoint.
pub type ObservationConnector = Arc<
    dyn Fn(Arc<dyn ObservationSocketFactory>, &'static str) -> BoxFuture<'static, TrailClientResult<ObservationOpening>>
        + Send
        + Sync,
>;

struct Config {
    client_kind: ClientKind,
    client_instance_id: String,
    factory: Arc<dyn ObservationSocketFactory>,
    clock: SharedClock,
    jitter: f64,
    connector: ObservationConnector,
}

#[derive(Default)]
struct Registry {
    /// The running driver's inbox; `None` when no driver runs.
    commands: Option<mpsc::UnboundedSender<Command>>,
    last_wire_number: u64,
}

fn locked(registry: &Mutex<Registry>) -> MutexGuard<'_, Registry> {
    registry.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

enum Command {
    Attach(Box<Subscription>),
    Detach(u64),
}

/// Type-erased delivery into one consumer's stream.
trait Sink: Send + Sync {
    fn value(&self, message: &str, revision: u64) -> TrailClientResult<()>;
    fn event(&self, message: &str, offset: u64) -> TrailClientResult<()>;
    fn push_dropped(&self, count: u64);
    fn resynchronized(&self);
    fn stale(&self, error: TrailClientError);
    fn current(&self);
    fn finish(&self, failure: Option<TrailClientError>);
}

struct TopicSink<V> {
    topic: TrailObservationTopic<V>,
    mailbox: Arc<Mailbox<V>>,
}

impl<V: Send + 'static> Sink for TopicSink<V> {
    fn value(&self, message: &str, revision: u64) -> TrailClientResult<()> {
        let value = self.topic.decode(message, TrailObservationPayloadKey::Value)?;
        self.mailbox.push(TrailObserved::Value { value, revision });
        Ok(())
    }

    fn event(&self, message: &str, offset: u64) -> TrailClientResult<()> {
        let value = self.topic.decode(message, TrailObservationPayloadKey::Event)?;
        self.mailbox.push(TrailObserved::Event { value, offset });
        Ok(())
    }

    fn push_dropped(&self, count: u64) {
        self.mailbox.push(TrailObserved::Dropped { count });
    }

    fn resynchronized(&self) {
        self.mailbox.push(TrailObserved::Resynchronized);
    }

    fn stale(&self, error: TrailClientError) {
        self.mailbox.push(TrailObserved::Stale(error));
    }

    fn current(&self) {
        self.mailbox.push(TrailObserved::Current);
    }

    fn finish(&self, failure: Option<TrailClientError>) {
        self.mailbox.finish(failure);
    }
}

#[derive(Clone, Copy)]
enum Position {
    State(u64),
    Flow(u64),
}

struct Subscription {
    /// Order of creation on this connection.
    wire_number: u64,
    wire_id: String,
    topic: &'static str,
    device_id: Option<String>,
    parameters: BTreeMap<String, String>,
    sink: Box<dyn Sink>,
    cursor: Option<(String, Position)>,
    on_wire: bool,
    /// The daemon answered `observe.subscribed` on the current connection.
    acknowledged: bool,
    stale: bool,
    /// When the daemon acknowledged it on the current connection.
    acknowledged_at: Option<u64>,
    /// A value or an event arrived since it was last (re)subscribed.
    proved_stable: bool,
    /// Resubscribes after the daemon ended it with a retryable reason (`sourceEnded`, a retryable
    /// error), with the connection's backoff schedule but counted per subscription.
    backoff: RetryBackoff,
    retry_at: Option<u64>,
}

/// The connection every observation of a client shares. Its streams keep it alive.
pub struct TrailLiveConnection {
    config: Arc<Config>,
    registry: Arc<Mutex<Registry>>,
}

impl TrailLiveConnection {
    pub fn new(client_kind: ClientKind, client_instance_id: impl Into<String>, connector: ObservationConnector) -> Self {
        Self::with_dependencies(
            client_kind,
            client_instance_id,
            Arc::new(SystemObservationSocketFactory),
            ContinuousRuntimeClock::shared(),
            JITTER,
            connector,
        )
    }

    pub(super) fn with_dependencies(
        client_kind: ClientKind,
        client_instance_id: impl Into<String>,
        factory: Arc<dyn ObservationSocketFactory>,
        clock: SharedClock,
        jitter: f64,
        connector: ObservationConnector,
    ) -> Self {
        let client_instance_id = client_instance_id.into();
        let config = Config { client_kind, client_instance_id, factory, clock, jitter, connector };
        Self { config: Arc::new(config), registry: Arc::default() }
    }

    /// Subscribes to `topic`; dropping the stream unsubscribes. Must be called on a Tokio runtime.
    pub fn stream<V: Send + 'static>(self: &Arc<Self>, topic: TrailObservationTopic<V>) -> TrailObservationStream<V> {
        let mailbox = Arc::new(Mailbox::new());
        let mut registry = locked(&self.registry);
        registry.last_wire_number += 1;
        let wire_number = registry.last_wire_number;
        let subscription = Subscription {
            wire_number,
            wire_id: format!("s{wire_number}"),
            topic: topic.name,
            device_id: topic.device_id.clone(),
            parameters: topic.parameters.clone(),
            sink: Box::new(TopicSink { topic, mailbox: mailbox.clone() }),
            cursor: None,
            on_wire: false,
            acknowledged: false,
            stale: false,
            acknowledged_at: None,
            proved_stable: false,
            backoff: backoff(self.config.jitter),
            retry_at: None,
        };
        let mut command = Command::Attach(Box::new(subscription));
        if let Some(commands) = &registry.commands {
            match commands.send(command) {
                Ok(()) => return TrailObservationStream { mailbox, wire_number, connection: self.clone() },
                // The driver's runtime is gone; a new driver takes the subscription.
                Err(mpsc::error::SendError(returned)) => command = returned,
            }
        }
        let (sender, commands) = mpsc::unbounded_channel();
        let driver = Driver {
            config: self.config.clone(),
            registry: self.registry.clone(),
            commands,
            subscriptions: BTreeMap::new(),
            connected_at: None,
            reached_stable: false,
        };
        // Cannot fail: the driver below holds the receiver.
        let _ = sender.send(command);
        registry.commands = Some(sender);
        drop(registry);
        tokio::spawn(driver.supervise());
        TrailObservationStream { mailbox, wire_number, connection: self.clone() }
    }
}

/// One observation: the values of a topic and what happens to the subscription. It ends after an
/// error, or without one when the daemon ends the subscription for good (its device is gone).
pub struct TrailObservationStream<V> {
    mailbox: Arc<Mailbox<V>>,
    wire_number: u64,
    connection: Arc<TrailLiveConnection>,
}

impl<V> TrailObservationStream<V> {
    /// Safe to drop at any time: an element is taken only when it is returned.
    pub async fn next(&mut self) -> Option<TrailClientResult<TrailObserved<V>>> {
        std::future::poll_fn(|context| self.mailbox.poll(context)).await
    }
}

impl<V> futures_util::Stream for TrailObservationStream<V> {
    type Item = TrailClientResult<TrailObserved<V>>;

    fn poll_next(self: Pin<&mut Self>, context: &mut Context<'_>) -> Poll<Option<Self::Item>> {
        self.mailbox.poll(context)
    }
}

impl<V> Drop for TrailObservationStream<V> {
    fn drop(&mut self) {
        if let Some(commands) = &locked(&self.connection.registry).commands {
            // A driver that is gone has no subscription left to remove.
            let _ = commands.send(Command::Detach(self.wire_number));
        }
    }
}

fn nanoseconds(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}

/// 100 ms doubling to 5 s.
fn backoff(jitter: f64) -> RetryBackoff {
    RetryBackoff::new(nanoseconds(INITIAL_BACKOFF), nanoseconds(MAXIMUM_BACKOFF), jitter)
}

struct Driver {
    config: Arc<Config>,
    registry: Arc<Mutex<Registry>>,
    commands: mpsc::UnboundedReceiver<Command>,
    /// By wire number, which is creation order.
    subscriptions: BTreeMap<u64, Box<Subscription>>,
    connected_at: Option<u64>,
    /// Set once the current connection proved stable (a subscription message arrived).
    reached_stable: bool,
}

impl Driver {
    async fn supervise(mut self) {
        let mut retries = backoff(self.config.jitter);
        loop {
            while let Ok(command) = self.commands.try_recv() {
                self.apply_offline(command);
            }
            if self.subscriptions.is_empty() {
                if self.retire() {
                    return;
                }
                // Whoever subscribed meanwhile starts from a fresh schedule.
                retries.reset();
                self.connected_at = None;
                continue;
            }
            let Some(opening) = self.open().await else { continue };
            let lost = match opening {
                Ok(opening) => {
                    let socket = opening.socket.clone();
                    let served = self.serve(opening).await;
                    socket.close().await;
                    served.err()
                }
                Err(error) => Some(error),
            };
            let Some(error) = lost else {
                retries.reset();
                self.connected_at = None;
                continue;
            };
            LOG.debug(
                "Observation connection lost.",
                &[
                    ("code", LogValue::public(error.code)),
                    ("attempt", LogValue::public(retries.attempts())),
                    ("subscriptions", LogValue::public(self.subscriptions.len())),
                ],
            );
            if is_fatal(&error) {
                for (_, subscription) in std::mem::take(&mut self.subscriptions) {
                    subscription.sink.finish(Some(error.clone()));
                }
                retries.reset();
                self.connected_at = None;
                continue;
            }
            self.mark_stale(&error);
            // Back off from scratch only when the connection that just died proved stable: a daemon
            // that welcomes and then drops must not be retried every 100 ms.
            let alive_long_enough = self.connected_at.is_some_and(|at| self.stable_since(at));
            if self.reached_stable || alive_long_enough {
                retries.reset();
            }
            self.reached_stable = false;
            self.connected_at = None;
            self.wait(Duration::from_nanos(retries.next_delay())).await;
        }
    }

    /// Ends this driver unless a command arrived meanwhile.
    fn retire(&mut self) -> bool {
        let registry = self.registry.clone();
        let mut registry = locked(&registry);
        match self.commands.try_recv() {
            Ok(command) => {
                self.apply_offline(command);
                false
            }
            Err(_) => {
                registry.commands = None;
                true
            }
        }
    }

    /// A command that arrives while there is no welcomed connection.
    fn apply_offline(&mut self, command: Command) {
        match command {
            Command::Attach(subscription) => {
                self.subscriptions.insert(subscription.wire_number, subscription);
            }
            Command::Detach(wire_number) => {
                if let Some(subscription) = self.subscriptions.remove(&wire_number) {
                    subscription.sink.finish(None);
                }
            }
        }
    }

    /// `None` when the last subscriber left before the socket opened.
    async fn open(&mut self) -> Option<TrailClientResult<ObservationOpening>> {
        let mut connecting = (self.config.connector)(self.config.factory.clone(), PATH);
        loop {
            tokio::select! {
                biased;
                Some(command) = self.commands.recv() => {
                    self.apply_offline(command);
                    if self.subscriptions.is_empty() {
                        return None;
                    }
                }
                opening = &mut connecting => return Some(opening),
            }
        }
    }

    async fn wait(&mut self, delay: Duration) {
        let clock = self.config.clock.clone();
        let mut sleep = clock.sleep_for(delay);
        loop {
            tokio::select! {
                biased;
                Some(command) = self.commands.recv() => {
                    self.apply_offline(command);
                    if self.subscriptions.is_empty() {
                        return;
                    }
                }
                () = &mut sleep => return,
            }
        }
    }

    /// Runs one connection until it fails. Returns normally when the last subscriber leaves. The
    /// caller closes the socket.
    async fn serve(&mut self, opening: ObservationOpening) -> TrailClientResult<()> {
        let socket = opening.socket;
        let version = opening.endpoint.protocol_version;
        self.reached_stable = false;
        self.connected_at = None;
        socket
            .send(encode(&ObserveHello {
                r#type: "observe.hello".to_owned(),
                version: ObserveVersion { major: i64::from(version.major), minor: i64::from(version.minor) },
                client: Some(ObserveClientInfo {
                    kind: Some(self.config.client_kind),
                    instance_id: Some(self.config.client_instance_id.clone()),
                    name: opening.endpoint.client_name.as_deref().and_then(TrailClientIdentity::sanitized_name),
                }),
            })?)
            .await?;
        let mut receiving = socket.receive();
        let welcome = loop {
            tokio::select! {
                biased;
                Some(command) = self.commands.recv() => {
                    self.apply_offline(command);
                    if self.subscriptions.is_empty() {
                        return Ok(());
                    }
                }
                message = &mut receiving => break text_of(message?)?,
            }
        };
        validate_welcome(&welcome)?;
        self.connected_at = Some(self.config.clock.now());
        let ordered: Vec<u64> = self.subscriptions.keys().copied().collect();
        for wire_number in ordered {
            self.send_subscribe(&socket, wire_number).await?;
        }
        let clock = self.config.clock.clone();
        let mut receiving = socket.receive();
        loop {
            let next_retry = self.subscriptions.values().filter_map(|subscription| subscription.retry_at).min();
            tokio::select! {
                biased;
                Some(command) = self.commands.recv() => {
                    self.apply_connected(&socket, command).await?;
                }
                message = &mut receiving => {
                    let text = text_of(message?)?;
                    self.handle(&socket, &text).await?;
                    receiving = socket.receive();
                }
                () = clock.sleep_until(next_retry.unwrap_or(u64::MAX)), if next_retry.is_some() => {
                    self.resubscribe_due(&socket).await?;
                }
            }
            if self.subscriptions.is_empty() {
                return Ok(());
            }
        }
    }

    async fn apply_connected(
        &mut self,
        socket: &Arc<dyn ObservationSocket>,
        command: Command,
    ) -> TrailClientResult<()> {
        match command {
            Command::Attach(subscription) => {
                let wire_number = subscription.wire_number;
                self.subscriptions.insert(wire_number, subscription);
                self.send_subscribe(socket, wire_number).await?;
            }
            Command::Detach(wire_number) => {
                let Some(subscription) = self.subscriptions.remove(&wire_number) else { return Ok(()) };
                subscription.sink.finish(None);
                if subscription.on_wire {
                    send_unsubscribe(socket, &subscription.wire_id, subscription.topic).await?;
                }
            }
        }
        Ok(())
    }

    fn mark_stale(&mut self, error: &TrailClientError) {
        for subscription in self.subscriptions.values_mut() {
            subscription.on_wire = false;
            subscription.acknowledged = false;
            if !subscription.stale {
                subscription.stale = true;
                subscription.sink.stale(error.clone());
            }
        }
    }

    /// The daemon ended one subscription but not for good (its source ended, or a retryable error
    /// such as the daemon shutting down): the stream goes stale once and the subscription is sent
    /// again after its own backoff, on the connection that is still up. If the connection dies
    /// meanwhile, the reconnect resubscribes it like every other subscription.
    fn resubscribe_later(&mut self, wire_number: u64, error: TrailClientError) {
        let now = self.config.clock.now();
        let Some(subscription) = self.subscriptions.get_mut(&wire_number) else { return };
        let alive_long_enough =
            subscription.acknowledged_at.is_some_and(|at| now.saturating_sub(at) >= nanoseconds(STABLE_AFTER));
        // Back off from scratch only when the subscription that just ended proved healthy: a source
        // that opens and then ends at once must not be resubscribed every 100 ms.
        if subscription.proved_stable || alive_long_enough {
            subscription.backoff.reset();
        }
        subscription.proved_stable = false;
        subscription.acknowledged_at = None;
        subscription.on_wire = false;
        subscription.acknowledged = false;
        let code = error.code;
        if !subscription.stale {
            subscription.stale = true;
            subscription.sink.stale(error);
        }
        let attempt = subscription.backoff.attempts();
        let delay = Duration::from_nanos(subscription.backoff.next_delay());
        subscription.retry_at = Some(monotonic_deadline(delay, now));
        LOG.debug(
            "Observation ended by the daemon; resubscribing.",
            &[
                ("topic", LogValue::private(subscription.topic)),
                ("code", LogValue::public(code)),
                ("attempt", LogValue::public(attempt)),
            ],
        );
    }

    async fn resubscribe_due(&mut self, socket: &Arc<dyn ObservationSocket>) -> TrailClientResult<()> {
        let now = self.config.clock.now();
        let due: Vec<u64> = self
            .subscriptions
            .values()
            .filter(|subscription| subscription.retry_at.is_some_and(|at| at <= now))
            .map(|subscription| subscription.wire_number)
            .collect();
        for wire_number in due {
            self.send_subscribe(socket, wire_number).await?;
        }
        Ok(())
    }

    async fn send_subscribe(
        &mut self,
        socket: &Arc<dyn ObservationSocket>,
        wire_number: u64,
    ) -> TrailClientResult<()> {
        let Some(subscription) = self.subscriptions.get_mut(&wire_number) else { return Ok(()) };
        subscription.retry_at = None;
        if subscription.on_wire {
            return Ok(());
        }
        subscription.on_wire = true;
        subscription.acknowledged = false;
        let signed = |position: u64| i64::try_from(position).unwrap_or(i64::MAX);
        let resume = subscription.cursor.as_ref().map(|(epoch, position)| {
            let (revision, offset) = match *position {
                Position::State(revision) => (Some(signed(revision)), None),
                Position::Flow(offset) => (None, Some(signed(offset))),
            };
            ObserveResume { epoch: epoch.clone(), revision, offset }
        });
        let message = encode(&ObserveSubscribe {
            r#type: "observe.subscribe".to_owned(),
            id: subscription.wire_id.clone(),
            topic: subscription.topic.to_owned(),
            device_id: subscription.device_id.clone(),
            params: (!subscription.parameters.is_empty()).then(|| subscription.parameters.clone()),
            resume,
        });
        let topic = subscription.topic;
        let sent = match message {
            Ok(message) => socket.send(message).await,
            Err(error) => Err(error),
        };
        if let Err(error) = sent {
            LOG.debug(
                "Observation subscribe was not sent; dropping the connection to retry.",
                &[("topic", LogValue::private(topic)), ("errorType", LogValue::error_type(&error))],
            );
            // Closing makes the read loop fail, which reconnects and resubscribes.
            socket.close().await;
        }
        Ok(())
    }

    /// The subscription a message is about.
    fn wire_number(&self, id: Option<&str>) -> Option<u64> {
        let id = id?;
        let number = id.strip_prefix('s')?.parse().ok()?;
        self.subscriptions.get(&number).filter(|subscription| subscription.wire_id == id).map(|_| number)
    }

    fn finish(&mut self, wire_number: u64, failure: Option<TrailClientError>) {
        if let Some(subscription) = self.subscriptions.remove(&wire_number) {
            subscription.sink.finish(failure);
        }
    }

    async fn handle(&mut self, socket: &Arc<dyn ObservationSocket>, text: &str) -> TrailClientResult<()> {
        let header: Header = serde_json::from_str(text).map_err(|_| decoding_error("envelope"))?;
        let target = self.wire_number(header.id.as_deref());
        if header.kind != "observe.error" && target.is_some() {
            self.reached_stable = true;
        }
        match header.kind.as_str() {
            "observe.subscribed" => {
                if let Some(wire_number) = target {
                    self.handle_subscribed(socket, wire_number, &header, text).await?;
                }
            }
            "observe.state" => {
                if let (Some(wire_number), Some(revision), true) = (target, header.revision, header.has_value) {
                    self.deliver(socket, wire_number, "state", |subscription| {
                        if let Some((_, position)) = &mut subscription.cursor {
                            *position = Position::State(revision);
                        }
                        subscription.stale = false;
                        subscription.proved_stable = true;
                        subscription.sink.value(text, revision)
                    })
                    .await?;
                }
            }
            "observe.event" => {
                if let (Some(wire_number), Some(offset), true) = (target, header.offset, header.has_event) {
                    self.deliver(socket, wire_number, "event", |subscription| {
                        if let Some((_, position)) = &mut subscription.cursor {
                            *position = Position::Flow(offset);
                        }
                        subscription.stale = false;
                        subscription.proved_stable = true;
                        subscription.sink.event(text, offset)
                    })
                    .await?;
                }
            }
            "observe.dropped" => {
                if let Some(subscription) = target.and_then(|number| self.subscriptions.get(&number)) {
                    subscription.sink.push_dropped(header.count.unwrap_or(0));
                }
            }
            "observe.unsubscribed" => {
                if let Some(wire_number) = target {
                    self.handle_unsubscribed(wire_number, header);
                }
            }
            "observe.error" => {
                let mapped = header.error.map(TrailClientError::from).unwrap_or_else(|| {
                    TrailClientError::new(
                        TrailClientErrorCode::DaemonUnavailable,
                        "The daemon closed the observation connection.",
                    )
                    .retryable(true)
                });
                // Without an id the error is about the connection itself: fatal for this
                // connection.
                let Some(id) = header.id else { return Err(mapped) };
                // With an id it rejects that one request. A pending subscribe ends that stream; any
                // other rejection (say, an unknown id on unsubscribe) is not worth a reconnect.
                let pending = target.filter(|number| {
                    self.subscriptions.get(number).is_some_and(|sub| sub.on_wire && !sub.acknowledged)
                });
                match pending {
                    Some(wire_number) => self.finish(wire_number, Some(mapped)),
                    None => LOG.debug(
                        "The daemon rejected an observation request.",
                        &[("id", LogValue::id(&id)), ("code", LogValue::public(mapped.code))],
                    ),
                }
            }
            "observe.pong" | "observe.welcome" => {}
            other => LOG.debug("Ignoring an unknown observation message.", &[("type", LogValue::private(other))]),
        }
        Ok(())
    }

    /// Only `client`, `deviceGone` and a non-retryable `error` finish the stream. `sourceEnded` and a
    /// retryable `error` (the daemon shutting down, a source that failed for now) leave it open: it
    /// goes stale and resubscribes.
    fn handle_unsubscribed(&mut self, wire_number: u64, header: Header) {
        match header.reason.as_deref().unwrap_or("") {
            "sourceEnded" => self.resubscribe_later(
                wire_number,
                TrailClientError::new(
                    TrailClientErrorCode::ObservationStale,
                    "The daemon ended the observation source; resubscribing.",
                )
                .retryable(true),
            ),
            "error" => {
                let error = header.error.map(TrailClientError::from).unwrap_or_else(|| {
                    TrailClientError::new(
                        TrailClientErrorCode::Internal,
                        "The daemon ended the observation with an error.",
                    )
                });
                if error.retryable {
                    self.resubscribe_later(wire_number, error);
                } else {
                    self.finish(wire_number, Some(error));
                }
            }
            "client" | "deviceGone" => self.finish(wire_number, None),
            _ => {
                LOG.debug(
                    "Observation ended for an unknown reason; finishing it.",
                    &[("reason", LogValue::private(header.reason.as_deref().unwrap_or("-")))],
                );
                self.finish(wire_number, None);
            }
        }
    }

    async fn handle_subscribed(
        &mut self,
        socket: &Arc<dyn ObservationSocket>,
        wire_number: u64,
        header: &Header,
        text: &str,
    ) -> TrailClientResult<()> {
        let now = self.config.clock.now();
        let (Some(subscription), Some(epoch)) = (self.subscriptions.get_mut(&wire_number), header.epoch.clone()) else {
            return Ok(());
        };
        let was_stale = subscription.stale;
        subscription.acknowledged = true;
        subscription.acknowledged_at = Some(now);
        subscription.stale = false;
        if header.topic_class.as_deref() == Some("flow") || header.offset.is_some() {
            subscription.cursor = Some((epoch, Position::Flow(header.offset.unwrap_or(0))));
            if header.resync == Some(true) {
                subscription.sink.resynchronized();
            }
            return Ok(());
        }
        let revision = header.revision.unwrap_or(0);
        subscription.cursor = Some((epoch, Position::State(revision)));
        if header.unchanged == Some(true) {
            if was_stale {
                subscription.sink.current();
            }
            return Ok(());
        }
        if !header.has_value {
            self.finish(wire_number, Some(decoding_error("value")));
            return Ok(());
        }
        self.deliver(socket, wire_number, "value", |subscription| subscription.sink.value(text, revision)).await
    }

    /// Applies a state change to a subscription and delivers it; a payload that does not decode ends
    /// that stream only, and tells the daemon to stop sending it.
    async fn deliver(
        &mut self,
        socket: &Arc<dyn ObservationSocket>,
        wire_number: u64,
        field: &'static str,
        body: impl FnOnce(&mut Subscription) -> TrailClientResult<()> + Send,
    ) -> TrailClientResult<()> {
        let Some(subscription) = self.subscriptions.get_mut(&wire_number) else { return Ok(()) };
        let Err(error) = body(subscription) else { return Ok(()) };
        let (wire_id, topic) = (subscription.wire_id.clone(), subscription.topic);
        LOG.debug(
            "Observation payload could not be decoded; ending that subscription.",
            &[
                ("topic", LogValue::private(topic)),
                ("field", LogValue::private(field)),
                ("code", LogValue::public(error.code)),
            ],
        );
        self.finish(wire_number, Some(error));
        // The last subscription leaving closes the socket, which ends it on the daemon too.
        if !self.subscriptions.is_empty() {
            send_unsubscribe(socket, &wire_id, topic).await?;
        }
        Ok(())
    }

    /// Whether a connection welcomed at `connected_at` has been up long enough to count as stable.
    fn stable_since(&self, connected_at: u64) -> bool {
        self.config.clock.now().saturating_sub(connected_at) >= nanoseconds(STABLE_AFTER)
    }
}

/// A failed unsubscribe is only logged: the read loop notices a dead connection.
async fn send_unsubscribe(
    socket: &Arc<dyn ObservationSocket>,
    wire_id: &str,
    topic: &'static str,
) -> TrailClientResult<()> {
    let message =
        encode(&ObserveUnsubscribe { r#type: "observe.unsubscribe".to_owned(), id: wire_id.to_owned() })?;
    if let Err(error) = socket.send(message).await {
        LOG.debug(
            "Observation unsubscribe was not sent.",
            &[("topic", LogValue::private(topic)), ("errorType", LogValue::error_type(&error))],
        );
    }
    Ok(())
}

fn is_fatal(error: &TrailClientError) -> bool {
    match error.code {
        TrailClientErrorCode::ProtocolMismatch
        | TrailClientErrorCode::HostTransportUnavailable
        | TrailClientErrorCode::Forbidden => true,
        // This client's build was replaced on disk: no daemon will ever be its build again.
        TrailClientErrorCode::DaemonUnavailable => {
            error.detail_value("reason") == Some(CLIENT_BUILD_REPLACED_REASON)
        }
        _ => false,
    }
}

fn validate_welcome(text: &str) -> TrailClientResult<()> {
    let header: Header = serde_json::from_str(text).map_err(|_| decoding_error("welcome"))?;
    if header.kind == "observe.error" {
        return Err(header.error.map_or_else(|| decoding_error("welcome"), TrailClientError::from));
    }
    if header.kind != "observe.welcome" || header.version != Some(ProtocolVersion::CURRENT) {
        return Err(decoding_error("welcome"));
    }
    Ok(())
}

fn text_of(message: ObservationSocketMessage) -> TrailClientResult<String> {
    let ObservationSocketMessage::Text(text) = message else { return Err(decoding_error("frameType")) };
    if text.len() > MAXIMUM_SERVER_MESSAGE_BYTES {
        return Err(decoding_error("frameSize"));
    }
    Ok(text)
}

fn encode(message: &impl Serialize) -> TrailClientResult<String> {
    serde_json::to_string(message).map_err(|_| {
        TrailClientError::new(TrailClientErrorCode::Internal, "The observation request could not be encoded.")
    })
}

/// The members every incoming message may carry, decoded once. The topic payload (`value` /
/// `event`) is never read here: topics decode it from the original text.
#[derive(Deserialize)]
struct Header {
    #[serde(rename = "type")]
    kind: String,
    id: Option<String>,
    epoch: Option<String>,
    #[serde(rename = "class")]
    topic_class: Option<String>,
    revision: Option<u64>,
    offset: Option<u64>,
    count: Option<u64>,
    reason: Option<String>,
    resync: Option<bool>,
    unchanged: Option<bool>,
    #[serde(default, deserialize_with = "lenient")]
    error: Option<trail_api::TrailError>,
    #[serde(default, deserialize_with = "lenient")]
    version: Option<ProtocolVersion>,
    #[serde(default, rename = "value", deserialize_with = "present")]
    has_value: bool,
    #[serde(default, rename = "event", deserialize_with = "present")]
    has_event: bool,
}

/// A malformed object degrades to `None`; callers substitute a generic error.
fn lenient<'de, D: Deserializer<'de>, T: serde::de::DeserializeOwned>(deserializer: D) -> Result<Option<T>, D::Error> {
    let value = Value::deserialize(deserializer)?;
    Ok(serde_json::from_value(value).ok())
}

fn present<'de, D: Deserializer<'de>>(deserializer: D) -> Result<bool, D::Error> {
    IgnoredAny::deserialize(deserializer)?;
    Ok(true)
}
