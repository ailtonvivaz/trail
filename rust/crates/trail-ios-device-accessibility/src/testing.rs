//! Fakes of the phone: a scripted byte channel, a scripted remote accessibility service and
//! scripted app and process tools.

mod device_services;

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_base::{Buffering, ThrowingEventSender, ThrowingEventStream, throwing_event_stream};
use trail_ios_device_contracts::{IosDeviceByteTransport, IosDeviceByteTransportFailure, IosDeviceRemoteAxOpening};

use crate::{
    AxpAttribute, AxpRequestType, AxpTranslationObject, BinaryPlistEntry, BinaryPlistValue, DtxCodec, DtxMessage,
    DtxStreamDecoder, KeyedArchive, KeyedArchiveBuilder, KeyedArchiveEntry, KeyedArchiveValue,
};

pub use device_services::*;

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

pub type ByteScript = Box<dyn Fn(&DtxMessage) -> Vec<Vec<u8>> + Send + Sync>;

#[derive(Default)]
struct TransportState {
    decoder: DtxStreamDecoder,
    written: Vec<DtxMessage>,
    closed: bool,
    step: Option<Duration>,
    /// What goes out at the next step.
    held: Vec<Vec<u8>>,
}

/// A scripted byte channel: every DTX message the client writes goes to the script, whose returned
/// byte blocks are delivered to the client.
pub struct FakeByteTransport {
    incoming: Mutex<Option<ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>>>,
    sender: ThrowingEventSender<Vec<u8>, IosDeviceByteTransportFailure>,
    state: Arc<Mutex<TransportState>>,
    script: ByteScript,
}

impl FakeByteTransport {
    pub fn new(script: impl Fn(&DtxMessage) -> Vec<Vec<u8>> + Send + Sync + 'static) -> Arc<Self> {
        let (sender, stream) = throwing_event_stream(Buffering::Unbounded);
        Arc::new(Self { incoming: Mutex::new(Some(stream)), sender, state: Arc::default(), script: Box::new(script) })
    }

    /// Answers the way a busy app does: the first request waits for `step`, and what is asked
    /// meanwhile is answered along with it.
    pub fn answer_in_steps(&self, step: Duration) {
        locked(&self.state).step = Some(step);
    }

    /// A phone that never answers.
    pub fn silent() -> Arc<Self> {
        Self::new(|_| Vec::new())
    }

    pub fn written(&self) -> Vec<DtxMessage> {
        locked(&self.state).written.clone()
    }

    pub fn is_closed(&self) -> bool {
        locked(&self.state).closed
    }

    pub fn selectors(&self) -> Vec<String> {
        self.written().iter().filter_map(DtxMessage::selector).collect()
    }

    pub fn push(&self, data: Vec<u8>) {
        self.sender.send(data);
    }

    pub fn end_from_peer(&self) {
        self.sender.finish();
    }
}

#[async_trait]
impl IosDeviceByteTransport for FakeByteTransport {
    fn incoming(&self) -> Option<ThrowingEventStream<Vec<u8>, IosDeviceByteTransportFailure>> {
        locked(&self.incoming).take()
    }

    async fn write(&self, data: &[u8]) -> Result<(), IosDeviceByteTransportFailure> {
        let messages = {
            let mut state = locked(&self.state);
            let Ok(decoded) = state.decoder.feed(data) else { return Ok(()) };
            state.written.extend(decoded.iter().cloned());
            decoded
        };
        let answers: Vec<_> = messages.iter().flat_map(|message| (self.script)(message)).collect();
        let mut state = locked(&self.state);
        let Some(step) = state.step.filter(|_| !answers.is_empty()) else {
            for answer in answers {
                self.sender.send(answer);
            }
            return Ok(());
        };
        let begins_a_step = state.held.is_empty();
        state.held.extend(answers);
        if begins_a_step {
            let (state, sender) = (self.state.clone(), self.sender.clone());
            tokio::spawn(async move {
                tokio::time::sleep(step).await;
                for answer in std::mem::take(&mut locked(&state).held) {
                    sender.send(answer);
                }
            });
        }
        Ok(())
    }

    async fn close(&self) {
        locked(&self.state).closed = true;
        self.sender.finish();
    }
}

/// Answers the handshake the way the phone does: its own capabilities and `hostAPIVersion` question,
/// and the `deviceAPIVersion` reply (26).
pub fn handshake_script(message: &DtxMessage) -> Option<Vec<Vec<u8>>> {
    match message.selector().as_deref() {
        Some("deviceAPIVersion") => {
            let mut reply = DtxMessage::new(message.identifier, DtxMessage::RESULT);
            reply.conversation_index = 1;
            reply.payload = KeyedArchive::encode(&KeyedArchiveValue::Integer(26));
            Some(vec![DtxCodec::encode(&reply)])
        }
        Some("_notifyOfPublishedCapabilities:") => {
            Some(vec![DtxCodec::invoke(100, "hostAPIVersion", Vec::new(), true)])
        }
        _ => None,
    }
}

/// The encoder of what the phone sends: an archived `AXPTranslatorResponse`, wrapped as the argument
/// of `processDataFromRemoteDevice:`. The sources only decode it.
pub struct AxpResponseEncoder;

impl AxpResponseEncoder {
    pub fn response(
        request_type: i64,
        error: i64,
        object: Option<AxpTranslationObject>,
        result: &KeyedArchiveValue,
    ) -> Vec<u8> {
        let mut builder = KeyedArchiveBuilder::new();
        let root = builder.reserve();
        let mut fields = vec![
            BinaryPlistEntry::new("associatedRequestType", BinaryPlistValue::Integer(request_type)),
            BinaryPlistEntry::new("attribute", BinaryPlistValue::Integer(0)),
            BinaryPlistEntry::new("notification", BinaryPlistValue::Integer(0)),
            BinaryPlistEntry::new("error", BinaryPlistValue::Integer(error)),
        ];
        let result = add(result, &mut builder);
        fields.push(BinaryPlistEntry::new("resultData", BinaryPlistValue::Uid(result as u64)));
        if let Some(object) = object {
            let slot = add_object(object, &mut builder);
            fields.push(BinaryPlistEntry::new("associatedTranslationObject", BinaryPlistValue::Uid(slot as u64)));
        }
        let class = builder.class_reference("AXPTranslatorResponse");
        fields.push(BinaryPlistEntry::new("$class", class));
        builder.set(root, BinaryPlistValue::Dictionary(fields));
        builder.finish(root)
    }

    /// The bytes of the whole DTX invoke the phone sends for one answer.
    pub fn wire(
        identifier: u32,
        request_type: i64,
        error: i64,
        object: Option<AxpTranslationObject>,
        result: &KeyedArchiveValue,
    ) -> Vec<u8> {
        let inner = Self::response(request_type, error, object, result);
        DtxCodec::invoke(
            identifier,
            "processDataFromRemoteDevice:",
            vec![KeyedArchive::encode(&KeyedArchiveValue::Data(inner))],
            false,
        )
    }
}

/// Like `KeyedArchiveBuilder::add`, but also archives translation objects, nested anywhere.
fn add(value: &KeyedArchiveValue, builder: &mut KeyedArchiveBuilder) -> usize {
    match value {
        KeyedArchiveValue::Object(object) => add_object(*object, builder),
        KeyedArchiveValue::Array(items) => {
            let references = items.iter().map(|item| BinaryPlistValue::Uid(add(item, builder) as u64)).collect();
            let class = builder.class_reference("NSArray");
            builder.add_plist(BinaryPlistValue::Dictionary(vec![
                BinaryPlistEntry::new("NS.objects", BinaryPlistValue::Array(references)),
                BinaryPlistEntry::new("$class", class),
            ]))
        }
        KeyedArchiveValue::Dictionary(entries) => {
            let mut keys = Vec::new();
            let mut values = Vec::new();
            for entry in entries {
                keys.push(BinaryPlistValue::Uid(add(&entry.key, builder) as u64));
                values.push(BinaryPlistValue::Uid(add(&entry.value, builder) as u64));
            }
            let class = builder.class_reference("NSDictionary");
            builder.add_plist(BinaryPlistValue::Dictionary(vec![
                BinaryPlistEntry::new("NS.keys", BinaryPlistValue::Array(keys)),
                BinaryPlistEntry::new("NS.objects", BinaryPlistValue::Array(values)),
                BinaryPlistEntry::new("$class", class),
            ]))
        }
        other => builder.add(other),
    }
}

fn add_object(object: AxpTranslationObject, builder: &mut KeyedArchiveBuilder) -> usize {
    let object_id = builder.add_plist(BinaryPlistValue::Integer(object.object_id as i64));
    let class = builder.class_reference("AXPTranslationObject");
    builder.add_plist(BinaryPlistValue::Dictionary(vec![
        BinaryPlistEntry::new("isApplicationElement", BinaryPlistValue::Bool(object.is_application_element)),
        BinaryPlistEntry::new("objectID", BinaryPlistValue::Uid(object_id as u64)),
        BinaryPlistEntry::new("pid", BinaryPlistValue::Integer(object.pid)),
        BinaryPlistEntry::new("$class", class),
    ]))
}

type SetValue = Arc<dyn Fn(&str) -> bool + Send + Sync>;
type Provider<T> = Arc<dyn Fn() -> T + Send + Sync>;

/// One element of the scripted service.
#[derive(Clone)]
pub struct FakeRemoteAxElement {
    pub label: String,
    pub identifier: String,
    /// In points, in the UI's orientation: x, y, width, height.
    pub frame: Option<(f64, f64, f64, f64)>,
    pub activation_point: Option<(f64, f64)>,
    pub children: Vec<u64>,
    pub automation_type: i64,
    pub is_visible: bool,
    /// Whether the app exposes it as an element of its own.
    pub is_element: bool,
    pub value: String,
    pub placeholder: String,
    pub traits: u64,
    pub set_value: Option<SetValue>,
    pub traits_provider: Option<Provider<u64>>,
    pub is_enabled: bool,
    pub is_focused: bool,
    /// When set, answers the value at each read (a field the keys of the test change).
    pub value_provider: Option<Provider<String>>,
    pub is_focused_provider: Option<Provider<bool>>,
}

impl Default for FakeRemoteAxElement {
    fn default() -> Self {
        Self {
            label: String::new(),
            identifier: String::new(),
            frame: None,
            activation_point: None,
            children: Vec::new(),
            automation_type: 1,
            is_visible: true,
            is_element: true,
            value: String::new(),
            placeholder: String::new(),
            traits: 0,
            set_value: None,
            traits_provider: None,
            is_enabled: true,
            is_focused: false,
            value_provider: None,
            is_focused_provider: None,
        }
    }
}

pub type FakeHit = Arc<dyn Fn(f64, f64) -> Option<u64> + Send + Sync>;

#[derive(Default)]
struct ServiceState {
    elements: HashMap<u64, FakeRemoteAxElement>,
    /// App root object id by process id (type 1 answers).
    app_roots: HashMap<i64, u64>,
    silent: bool,
    held_handshake: Option<oneshot::Sender<Vec<u8>>>,
    open_failure: Option<IosDeviceByteTransportFailure>,
    transports: Vec<Arc<FakeByteTransport>>,
    request_types: Vec<i64>,
    requested_pids: Vec<i64>,
    next_identifier: u32,
    /// Which element answers a hit test at a point in the UI's space (type 6); `None` = nothing.
    hit: Option<FakeHit>,
    hit_points: Vec<(f64, f64)>,
    /// The process that draws an element, when not this service's app.
    owners: HashMap<u64, i64>,
}

/// A scripted remote accessibility service of a phone: answers the handshake, decodes every
/// `processDataFromHost:` request and answers it from a configured tree. `silent` swallows the
/// requests (the handshake still works, like a stuck `axauditd` that accepts connections).
pub struct FakeRemoteAxService {
    state: Arc<Mutex<ServiceState>>,
    /// Pid stamped on the elements the test adds.
    pub pid: i64,
}

impl Default for FakeRemoteAxService {
    fn default() -> Self {
        Self::new(4242)
    }
}

impl FakeRemoteAxService {
    pub fn new(pid: i64) -> Self {
        Self { state: Arc::new(Mutex::new(ServiceState { next_identifier: 200, ..ServiceState::default() })), pid }
    }

    pub fn add(&self, id: u64, element: FakeRemoteAxElement) {
        locked(&self.state).elements.insert(id, element);
    }

    pub fn update(&self, id: u64, change: impl FnOnce(&mut FakeRemoteAxElement)) {
        if let Some(element) = locked(&self.state).elements.get_mut(&id) {
            change(element);
        }
    }

    /// The root element of the app with `pid` (default: this service's), answered to a type 1
    /// request.
    pub fn set_app_root(&self, id: u64, pid: Option<i64>) {
        locked(&self.state).app_roots.insert(pid.unwrap_or(self.pid), id);
    }

    pub fn remove_app_root(&self, pid: i64) {
        locked(&self.state).app_roots.remove(&pid);
    }

    /// Leave the next deviceAPIVersion unanswered until the test pushes the reply.
    pub fn hold_next_handshake(&self) -> oneshot::Receiver<Vec<u8>> {
        let (send, reply) = oneshot::channel();
        locked(&self.state).held_handshake = Some(send);
        reply
    }

    pub fn set_hit(&self, hit: Option<FakeHit>) {
        locked(&self.state).hit = hit;
    }

    /// Says element `id` is drawn by another process: a hit test on it, and the element that holds
    /// it, answer that pid.
    pub fn set_owner(&self, id: u64, pid: i64) {
        locked(&self.state).owners.insert(id, pid);
    }

    /// The point of every hit test received, in order.
    pub fn hit_points(&self) -> Vec<(f64, f64)> {
        locked(&self.state).hit_points.clone()
    }

    pub fn set_silent(&self, silent: bool) {
        locked(&self.state).silent = silent;
    }

    pub fn set_open_failure(&self, failure: Option<IosDeviceByteTransportFailure>) {
        locked(&self.state).open_failure = failure;
    }

    pub fn transports(&self) -> Vec<Arc<FakeByteTransport>> {
        locked(&self.state).transports.clone()
    }

    /// The type of every `processDataFromHost:` request received, in order, over every connection.
    pub fn request_types(&self) -> Vec<i64> {
        locked(&self.state).request_types.clone()
    }

    /// The `pid` parameter of every type 1 request.
    pub fn requested_pids(&self) -> Vec<i64> {
        locked(&self.state).requested_pids.clone()
    }

    pub fn request_count(&self) -> usize {
        locked(&self.state).request_types.len()
    }
}

#[async_trait]
impl IosDeviceRemoteAxOpening for FakeRemoteAxService {
    async fn open_remote_ax(
        &self,
        _timeout: Duration,
    ) -> Result<Arc<dyn IosDeviceByteTransport>, IosDeviceByteTransportFailure> {
        if let Some(failure) = locked(&self.state).open_failure.clone() {
            return Err(failure);
        }
        let state = self.state.clone();
        let pid = self.pid;
        let transport = FakeByteTransport::new(move |message| script(&state, pid, message));
        locked(&self.state).transports.push(transport.clone());
        Ok(transport)
    }
}

fn script(state: &Mutex<ServiceState>, pid: i64, message: &DtxMessage) -> Vec<Vec<u8>> {
    if let Some(mut reply) = handshake_script(message) {
        if message.selector().as_deref() == Some("deviceAPIVersion")
            && let Some(held) = locked(state).held_handshake.take()
        {
            held.send(reply.pop().unwrap()).unwrap();
        }
        return reply;
    }
    if message.selector().as_deref() != Some("processDataFromHost:") {
        return Vec::new();
    }
    let Some(Ok(KeyedArchiveValue::Data(inner))) = message.arguments.first().map(|bytes| KeyedArchive::decode(bytes))
    else {
        return Vec::new();
    };
    let Ok(KeyedArchiveValue::Other { class_name, fields }) = KeyedArchive::decode(&inner) else {
        return Vec::new();
    };
    if class_name != "AXPTranslatorRequest" {
        return Vec::new();
    }
    let field = |name: &str| fields.iter().find(|field| field.name == name).map(|field| &field.value);
    let parameter = |name: &str| field("parameters").and_then(|parameters| parameters.value_for_string_key(name));
    let kind = field("requestType").and_then(KeyedArchiveValue::integer_value).unwrap_or(0);
    let requested_pid = match parameter("pid") {
        Some(KeyedArchiveValue::Integer(value)) => Some(*value),
        _ => None,
    };
    let target = match field("translation") {
        Some(KeyedArchiveValue::Object(object)) => Some(*object),
        _ => None,
    };
    let hit_point = match parameter("point") {
        Some(KeyedArchiveValue::Point { x, y }) => Some((*x, *y)),
        _ => None,
    };
    let mut state = locked(state);
    state.request_types.push(kind);
    state.requested_pids.extend(requested_pid);
    if state.silent {
        return Vec::new();
    }
    state.next_identifier += 1;
    let identifier = state.next_identifier;
    let answer = |error, object, result: KeyedArchiveValue| {
        vec![AxpResponseEncoder::wire(identifier, kind, error, object, &result)]
    };
    let refused = || answer(1, None, KeyedArchiveValue::Null);
    let element_of = |id: u64, owner: i64, is_application_element| AxpTranslationObject {
        pid: owner,
        object_id: id,
        is_application_element,
    };
    match AxpRequestType::from_raw_value(kind) {
        Some(AxpRequestType::ApplicationObject) => {
            let root = requested_pid.and_then(|pid| state.app_roots.get(&pid).map(|id| element_of(*id, pid, true)));
            answer(0, None, root.map_or(KeyedArchiveValue::Null, KeyedArchiveValue::Object))
        }
        Some(AxpRequestType::CanSetAttribute | AxpRequestType::SetAttribute) => {
            let value_attribute = field("attributeType").and_then(KeyedArchiveValue::integer_value) == Some(53);
            let setter = target.and_then(|target| state.elements.get(&target.object_id)?.set_value.clone());
            let (true, Some(setter)) = (value_attribute, setter) else { return refused() };
            let accepted = kind == AxpRequestType::CanSetAttribute.raw_value()
                || parameter("value").and_then(KeyedArchiveValue::string_value).is_some_and(|value| setter(value));
            answer(0, target, KeyedArchiveValue::Bool(accepted))
        }
        Some(AxpRequestType::Attributes) => {
            match target.and_then(|target| state.elements.get(&target.object_id).map(|element| (target, element))) {
                Some((target, element)) => answer(0, Some(target), attributes(element, target.pid, &state.owners)),
                None => answer(1, target, KeyedArchiveValue::Null),
            }
        }
        Some(AxpRequestType::HitTest) => {
            let Some((x, y)) = hit_point else { return refused() };
            state.hit_points.push((x, y));
            let found = state.hit.as_ref().and_then(|hit| hit(x, y));
            let object = found.map(|id| element_of(id, state.owners.get(&id).copied().unwrap_or(pid), false));
            answer(0, None, object.map_or(KeyedArchiveValue::Null, KeyedArchiveValue::Object))
        }
        _ => refused(),
    }
}

fn attributes(element: &FakeRemoteAxElement, pid: i64, owners: &HashMap<u64, i64>) -> KeyedArchiveValue {
    let entry = |attribute: AxpAttribute, value| {
        KeyedArchiveEntry::new(KeyedArchiveValue::Integer(attribute.raw_value()), value)
    };
    let value = element.value_provider.as_ref().map_or_else(|| element.value.clone(), |provide| provide());
    let traits = element.traits_provider.as_ref().map_or(element.traits, |provide| provide());
    let focused = element.is_focused_provider.as_ref().map_or(element.is_focused, |provide| provide());
    let children = element
        .children
        .iter()
        .map(|id| {
            let pid = owners.get(id).copied().unwrap_or(pid);
            KeyedArchiveValue::Object(AxpTranslationObject { pid, object_id: *id, is_application_element: false })
        })
        .collect();
    let mut entries = vec![
        entry(AxpAttribute::Label, KeyedArchiveValue::String(element.label.clone())),
        entry(AxpAttribute::Identifier, KeyedArchiveValue::String(element.identifier.clone())),
        entry(AxpAttribute::AutomationType, KeyedArchiveValue::Integer(element.automation_type)),
        entry(AxpAttribute::IsElement, KeyedArchiveValue::Bool(element.is_element)),
        entry(AxpAttribute::IsVisible, KeyedArchiveValue::Bool(element.is_visible)),
        entry(AxpAttribute::Value, KeyedArchiveValue::String(value)),
        entry(AxpAttribute::Placeholder, KeyedArchiveValue::String(element.placeholder.clone())),
        entry(AxpAttribute::Traits, KeyedArchiveValue::Integer(traits as i64)),
        entry(AxpAttribute::IsEnabled, KeyedArchiveValue::Bool(element.is_enabled)),
        entry(AxpAttribute::IsFocused, KeyedArchiveValue::Bool(focused)),
        entry(AxpAttribute::NavigationOrder, KeyedArchiveValue::Array(children)),
    ];
    if let Some((x, y, width, height)) = element.frame {
        entries.push(entry(AxpAttribute::Frame, KeyedArchiveValue::Rect { x, y, width, height }));
    }
    if let Some((x, y)) = element.activation_point {
        entries.push(entry(AxpAttribute::ActivationPoint, KeyedArchiveValue::Point { x, y }));
    }
    KeyedArchiveValue::Dictionary(entries)
}
