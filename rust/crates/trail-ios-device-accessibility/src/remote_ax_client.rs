//! Client of `com.apple.accessibility.axAuditDaemon.remoteAXService`: DTX over a byte channel, with
//! archived `AXPTranslatorRequest`s sent by `processDataFromHost:` and the phone's answers (and
//! unrequested pushes) coming back by `processDataFromRemoteDevice:`.
//!
//! The phone answers one request at a time, in the order they arrive. Answers have no id: they are
//! matched by that order and by type, and a batch counts only once all of its answers came.
//! `treeDump` pushes and notifications are only a "something changed" signal (their content is
//! wrong).
//!
//! Logging never carries labels, values or identifiers: only counts, types and times.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::{Duration, Instant};

use thiserror::Error;
use tokio::sync::oneshot;
use trail_base::{
    Buffering, EventSender, EventStream, OnDrop, OwnedTask, ThrowingEventSender, ThrowingEventStream, event_stream,
    throwing_event_stream,
};
use trail_ios_device_contracts::{IosDeviceByteTransport, IosDeviceByteTransportFailure};
use trail_logging::{Area, LogValue, Logger};

use crate::axp_messages::{AxpCodec, AxpTranslatorRequest, AxpTranslatorResponse};
use crate::dtx_message::{DtxCodec, DtxMessage, DtxStreamDecoder};
use crate::keyed_archive::{KeyedArchive, KeyedArchiveEntry, KeyedArchiveValue};

static LOG: Logger = Logger::new(Area::Ios, "device-ax");

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum RemoteAxError {
    /// The phone did not answer in time. The client is poisoned: answers carry no request id, so a
    /// late answer could be taken for the next request's.
    #[error("the request of type {request_type} timed out")]
    Timeout { request_type: i64 },
    #[error("closed: {0}")]
    Closed(String),
    #[error("handshake failed: {0}")]
    HandshakeFailed(String),
    /// A request was sent after a timeout or a close.
    #[error("poisoned")]
    Poisoned,
    #[error("transport: {0}")]
    Transport(String),
}

type Waiter<T> = oneshot::Sender<Result<T, RemoteAxError>>;

/// A request whose answer has not arrived.
struct Pending {
    request_type: i64,
    waiter: Waiter<AxpTranslatorResponse>,
}

/// The type of a request and where its answer comes.
type Waiting = (i64, oneshot::Receiver<Result<AxpTranslatorResponse, RemoteAxError>>);

#[derive(Default)]
struct State {
    next_message_id: u32,
    closed_reason: Option<String>,
    poisoned: bool,
    device_api_version: Option<i64>,
    reply_waiter: Option<(u32, Waiter<KeyedArchiveValue>)>,
    /// The requests in flight, the first one sent in front.
    pending: VecDeque<Pending>,
}

struct Shared {
    transport: Arc<dyn IosDeviceByteTransport>,
    request_timeout: Duration,
    state: Mutex<State>,
    /// Serializes batches of requests, first come first served.
    gate: tokio::sync::Mutex<()>,
    pushes: EventSender<()>,
    reader: Mutex<Option<OwnedTask<()>>>,
}

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub struct RemoteAxClient {
    shared: Arc<Shared>,
    pushes: Mutex<Option<EventStream<()>>>,
}

impl RemoteAxClient {
    pub const HOST_API_VERSION: u64 = 7;
    pub const DEFAULT_REQUEST_TIMEOUT: Duration = Duration::from_secs(3);
    pub const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

    /// Opens the session: capabilities, `deviceAPIVersion`, `clientNeedsAccessibility: YES`.
    pub async fn open(
        transport: Arc<dyn IosDeviceByteTransport>,
        request_timeout: Duration,
        handshake_timeout: Duration,
    ) -> Result<Self, RemoteAxError> {
        let (pushes, stream) = event_stream(Buffering::Newest(1));
        let incoming = transport.incoming();
        let shared = Arc::new(Shared {
            transport: transport.clone(),
            request_timeout,
            state: Mutex::new(State { next_message_id: 1, ..State::default() }),
            gate: tokio::sync::Mutex::new(()),
            pushes,
            reader: Mutex::new(None),
        });
        let client = Self { shared, pushes: Mutex::new(Some(stream)) };
        client.start_reading(incoming);
        // An open that is dropped halfway still closes the channel.
        let abandoned = OnDrop::new(move || {
            if let Ok(runtime) = tokio::runtime::Handle::try_current() {
                runtime.spawn(async move { transport.close().await });
            }
        });
        let outcome = client.shared.handshake(handshake_timeout).await;
        abandoned.disarm();
        match outcome {
            Ok(()) => Ok(client),
            Err(error) => {
                client.shared.close(false).await;
                Err(error)
            }
        }
    }

    pub fn is_usable(&self) -> bool {
        let state = locked(&self.shared.state);
        state.closed_reason.is_none() && !state.poisoned
    }

    pub fn device_api_version(&self) -> Option<i64> {
        locked(&self.shared.state).device_api_version
    }

    /// One value per push, with no content. There is one consumer: a later call gets `None`.
    pub fn pushes(&self) -> Option<EventStream<()>> {
        locked(&self.pushes).take()
    }

    /// Sends one request and waits for its answer (3 s by default). Never call it for a process that
    /// is not on screen, nor for type 11 (not in the API). A caller that goes away does not abandon
    /// the exchange: the answer is still consumed before the next request goes out.
    pub async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError> {
        self.request_all(vec![request]).next().await?.ok_or_else(|| RemoteAxError::Closed("closed".into()))
    }

    /// `request` for several sent together: their answers in the order asked, up to the first
    /// failure. An app busy with its interface answers between two steps of it, and then answers
    /// everything that waits: one at a time, each request waits for the next step.
    pub fn request_all(
        &self,
        requests: Vec<AxpTranslatorRequest>,
    ) -> ThrowingEventStream<AxpTranslatorResponse, RemoteAxError> {
        let (answers, stream) = throwing_event_stream(Buffering::Unbounded);
        let shared = self.shared.clone();
        tokio::spawn(async move { shared.request_all(requests, answers).await });
        stream
    }

    /// Tells the phone this client is gone (`clientNeedsAccessibility: NO`) and closes. Idempotent.
    pub async fn close(&self) {
        self.shared.close(true).await;
    }

    /// Closes without the goodbye.
    pub async fn close_silently(&self) {
        self.shared.close(false).await;
    }

    fn start_reading(&self, incoming: Option<ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>>) {
        let shared = Arc::downgrade(&self.shared);
        let task = OwnedTask::spawn(read(shared, incoming));
        *locked(&self.shared.reader) = Some(task);
    }
}

async fn read(shared: Weak<Shared>, incoming: Option<ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>>) {
    let mut decoder = DtxStreamDecoder::new();
    let reason = match incoming {
        Some(mut stream) => loop {
            match stream.next().await {
                Ok(Some(chunk)) => {
                    let Some(shared) = shared.upgrade() else { return };
                    match decoder.feed(&chunk) {
                        Ok(messages) => {
                            for message in messages {
                                shared.handle(message).await;
                            }
                        }
                        Err(_) => {
                            LOG.debug("remote AX stream could not be decoded", &[]);
                            break "decode error";
                        }
                    }
                }
                Ok(None) => break "peer closed",
                Err(_) => break "link error",
            }
        },
        // The channel's stream was already taken: nothing will ever arrive.
        None => "link error",
    };
    if let Some(shared) = shared.upgrade() {
        shared.ended(reason).await;
    }
}

impl Shared {
    async fn request_all(
        &self,
        requests: Vec<AxpTranslatorRequest>,
        answers: ThrowingEventSender<AxpTranslatorResponse, RemoteAxError>,
    ) {
        let _gate = self.gate.lock().await;
        let started = Instant::now();
        let outcome = match self.register(&requests) {
            Ok(waiting) => {
                let outcome = self.exchange(&requests, waiting, &answers).await;
                if outcome.is_err() {
                    // What is still on its way could be taken for the answer of a later request.
                    self.poison();
                    self.close(false).await;
                }
                outcome
            }
            Err(refused) => Err(refused),
        };
        let message = if outcome.is_ok() { "remote AX requests answered" } else { "remote AX requests failed" };
        LOG.debug(
            message,
            &[
                ("type", LogValue::public(requests.first().map_or(0, |request| request.request_type.raw_value()))),
                ("count", LogValue::public(requests.len())),
                ("ms", LogValue::public(started.elapsed().as_millis())),
            ],
        );
        match outcome {
            Ok(()) => answers.finish(),
            Err(error) => answers.fail(error),
        }
    }

    /// The waiters of the requests, before they go out: every answer finds its own.
    fn register(&self, requests: &[AxpTranslatorRequest]) -> Result<Vec<Waiting>, RemoteAxError> {
        let mut state = locked(&self.state);
        if let Some(reason) = &state.closed_reason {
            return Err(RemoteAxError::Closed(reason.clone()));
        }
        if state.poisoned {
            return Err(RemoteAxError::Poisoned);
        }
        let register = |request: &AxpTranslatorRequest| {
            let request_type = request.request_type.raw_value();
            let (waiter, answer) = oneshot::channel();
            state.pending.push_back(Pending { request_type, waiter });
            (request_type, answer)
        };
        Ok(requests.iter().map(register).collect())
    }

    async fn exchange(
        &self,
        requests: &[AxpTranslatorRequest],
        waiting: Vec<Waiting>,
        answers: &ThrowingEventSender<AxpTranslatorResponse, RemoteAxError>,
    ) -> Result<(), RemoteAxError> {
        let first = requests.first().map_or(0, |request| request.request_type.raw_value());
        let sending = async {
            for request in requests {
                self.send(AxpCodec::encode_host_payload(request)).await?;
            }
            Ok(())
        };
        tokio::time::timeout(self.request_timeout, sending)
            .await
            .unwrap_or(Err(RemoteAxError::Timeout { request_type: first }))?;
        for (request_type, mut answer) in waiting {
            let received = match tokio::time::timeout(self.request_timeout, &mut answer).await {
                Ok(received) => received.unwrap_or_else(|_| Err(RemoteAxError::Closed("closed".into()))),
                // Answered while the timer fired, or not at all.
                Err(_) => answer.try_recv().unwrap_or(Err(RemoteAxError::Timeout { request_type })),
            };
            // A caller that went away does not end the exchange: the answers still come.
            answers.send(received?);
        }
        Ok(())
    }

    async fn handshake(&self, timeout: Duration) -> Result<(), RemoteAxError> {
        let entry = |key: &str, value: i64| {
            KeyedArchiveEntry::new(KeyedArchiveValue::String(key.to_owned()), KeyedArchiveValue::Integer(value))
        };
        let capabilities = KeyedArchive::encode(&KeyedArchiveValue::Dictionary(vec![
            entry("com.apple.private.DTXBlockCompression", 2),
            entry("com.apple.private.DTXConnection", 1),
        ]));
        self.send_invoke("_notifyOfPublishedCapabilities:", vec![capabilities], false).await?;
        // Registered before the question goes out, so its answer always finds the waiter.
        let reply = {
            let mut state = locked(&self.state);
            if let Some(reason) = &state.closed_reason {
                return Err(RemoteAxError::Closed(reason.clone()));
            }
            let (sender, receiver) = oneshot::channel();
            state.reply_waiter = Some((state.next_message_id, sender));
            receiver
        };
        let exchange = async {
            self.send_invoke("deviceAPIVersion", Vec::new(), true).await?;
            reply.await.unwrap_or_else(|_| Err(RemoteAxError::Closed("closed".into())))
        };
        let reply = match tokio::time::timeout(timeout, exchange).await {
            Ok(reply) => reply?,
            Err(_) => {
                let error = RemoteAxError::HandshakeFailed("deviceAPIVersion did not answer".into());
                self.fail_reply_waiter(error.clone());
                return Err(error);
            }
        };
        locked(&self.state).device_api_version = reply.integer_value();
        let yes = KeyedArchive::encode(&KeyedArchiveValue::Bool(true));
        self.send_invoke("clientNeedsAccessibility:", vec![yes], false).await
    }

    async fn send_invoke(
        &self,
        selector: &str,
        arguments: Vec<Vec<u8>>,
        expects_reply: bool,
    ) -> Result<(), RemoteAxError> {
        let identifier = {
            let mut state = locked(&self.state);
            let identifier = state.next_message_id;
            state.next_message_id = state.next_message_id.wrapping_add(1);
            identifier
        };
        self.write(&DtxCodec::invoke(identifier, selector, arguments, expects_reply)).await
    }

    /// Sends an AXP request: `processDataFromHost:` with the archived request as its argument.
    async fn send(&self, host_payload: Vec<u8>) -> Result<(), RemoteAxError> {
        self.send_invoke("processDataFromHost:", vec![host_payload], false).await
    }

    async fn write(&self, data: &[u8]) -> Result<(), RemoteAxError> {
        self.transport.write(data).await.map_err(|error| RemoteAxError::Transport(format!("{error:?}")))
    }

    async fn handle(&self, message: DtxMessage) {
        if message.kind == DtxMessage::BLOCK_COMPRESSED {
            LOG.debug(
                "remote AX message is compressed and was not decoded",
                &[("bytes", LogValue::public(message.wire_bytes))],
            );
            return;
        }
        if message.conversation_index != 0 {
            let value = if message.payload.is_empty() {
                KeyedArchiveValue::Null
            } else {
                // An unreadable reply stands for no value; the waiter decides what that means.
                KeyedArchive::decode(&message.payload).unwrap_or_else(|error| {
                    LOG.debug(
                        "remote AX reply archive not decoded",
                        &[
                            ("bytes", LogValue::public(message.payload.len())),
                            ("error.type", LogValue::error_type(&error)),
                            ("error", LogValue::error(&error)),
                        ],
                    );
                    KeyedArchiveValue::Null
                })
            };
            let waiter = {
                let mut state = locked(&self.state);
                if state.reply_waiter.as_ref().is_some_and(|(id, _)| *id == message.identifier) {
                    state.reply_waiter.take()
                } else {
                    None
                }
            };
            if let Some((_, waiter)) = waiter
                && waiter.send(Ok(value)).is_err()
            {
                LOG.debug("remote AX reply arrived after its waiter left", &[]);
            }
            return;
        }
        let selector = message.selector().unwrap_or_default();
        if message.expects_reply {
            let mut reply = DtxMessage::new(message.identifier, DtxMessage::ACKNOWLEDGEMENT);
            reply.conversation_index = message.conversation_index.wrapping_add(1);
            reply.channel = message.channel;
            if selector == "hostAPIVersion" {
                reply.kind = DtxMessage::RESULT;
                reply.payload =
                    KeyedArchive::encode(&KeyedArchiveValue::Integer(RemoteAxClient::HOST_API_VERSION as i64));
            }
            if self.write(&DtxCodec::encode(&reply)).await.is_err() {
                self.ended("write failed").await;
                return;
            }
        }
        if selector != "processDataFromRemoteDevice:" {
            return;
        }
        let Some(argument) = message.arguments.first() else { return };
        let Some(response) = AxpCodec::decode_remote_payload(argument) else {
            LOG.debug("remote AX payload is not an AXP response", &[("bytes", LogValue::public(argument.len()))]);
            return;
        };
        if response.result.value_for_string_key("treeDump").is_some() || response.notification != 0 {
            self.pushes.send(());
            return;
        }
        let waiting = {
            let mut state = locked(&self.state);
            if state.pending.front().is_some_and(|pending| pending.request_type == response.request_type) {
                state.pending.pop_front()
            } else {
                None
            }
        };
        if let Some(Pending { waiter, .. }) = waiting
            && waiter.send(Ok(response)).is_err()
        {
            LOG.debug("remote AX answer arrived after its waiter left", &[]);
        }
    }

    /// No request goes out any more.
    fn poison(&self) {
        let mut state = locked(&self.state);
        state.poisoned = true;
        state.pending.clear();
    }

    fn fail_reply_waiter(&self, error: RemoteAxError) {
        let waiter = locked(&self.state).reply_waiter.take();
        if let Some((_, waiter)) = waiter {
            // A handshake that stopped waiting has nobody to tell.
            let _ = waiter.send(Err(error));
        }
    }

    fn fail_all(&self, error: RemoteAxError) {
        let pending = std::mem::take(&mut locked(&self.state).pending);
        for Pending { waiter, .. } in pending {
            // A request that stopped waiting has nobody to tell.
            let _ = waiter.send(Err(error.clone()));
        }
        self.fail_reply_waiter(error);
        self.pushes.finish();
    }

    /// The channel ended by itself.
    async fn ended(&self, reason: &str) {
        {
            let mut state = locked(&self.state);
            if state.closed_reason.is_some() {
                return;
            }
            state.closed_reason = Some(reason.to_owned());
        }
        self.fail_all(RemoteAxError::Closed(reason.to_owned()));
        self.transport.close().await;
    }

    async fn close(&self, notify: bool) {
        if locked(&self.state).closed_reason.is_none() {
            if notify {
                let no = KeyedArchive::encode(&KeyedArchiveValue::Bool(false));
                if self.send_invoke("clientNeedsAccessibility:", vec![no], false).await.is_err() {
                    LOG.debug("remote AX could not tell the phone the client is gone", &[]);
                }
            }
            locked(&self.state).closed_reason = Some("closed".into());
        }
        self.fail_all(RemoteAxError::Closed("closed".into()));
        // Dropping the reader task stops it.
        let reader = locked(&self.reader).take();
        drop(reader);
        self.transport.close().await;
    }
}
