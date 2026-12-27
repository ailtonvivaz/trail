//! Reads the accessibility tree of the apps on screen, one element per request.
//!
//! It only ever asks about processes it was told about: the app on screen, the web content processes
//! that app points at (`remotePID`), and explicitly named roots such as the SpringBoard. Asking a
//! background process freezes the phone's `axauditd` for everybody, so any other process is skipped,
//! never requested.
//!
//! Logging carries counts, pids, types and times, never labels, values or identifiers.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use futures_util::stream::{self, BoxStream, StreamExt as _, TryStreamExt as _};
use tokio::time::Instant;
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::ScreenPoint;

use crate::axp_messages::{AxpAttribute, AxpTranslationObject, AxpTranslatorRequest, AxpTranslatorResponse};
use crate::ios_device_ax_error::{IosDeviceAxError, IosDeviceAxReadError};
use crate::keyed_archive::KeyedArchiveValue;
use crate::remote_ax_client::{RemoteAxClient, RemoteAxError};

static LOG: Logger = Logger::new(Area::Ios, "device-ax-reader");

/// What the reader needs from the connection: requests and their answers. `RemoteAxClient` is it;
/// tests use a fake.
#[async_trait]
pub trait RemoteAxRequesting: Send + Sync {
    async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError>;

    /// The answers of all of them, in the order asked and up to the first failure.
    fn request_all(
        &self,
        requests: Vec<AxpTranslatorRequest>,
    ) -> BoxStream<'_, Result<AxpTranslatorResponse, RemoteAxError>> {
        stream::iter(requests).then(|request| self.request(request)).boxed()
    }
}

#[async_trait]
impl RemoteAxRequesting for RemoteAxClient {
    async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError> {
        RemoteAxClient::request(self, request).await
    }

    fn request_all(
        &self,
        requests: Vec<AxpTranslatorRequest>,
    ) -> BoxStream<'_, Result<AxpTranslatorResponse, RemoteAxError>> {
        RemoteAxClient::request_all(self, requests).boxed()
    }
}

/// A frame as the phone reports it, standardized (no negative size).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosDeviceAxFrame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl IosDeviceAxFrame {
    pub fn new(x: f64, y: f64, width: f64, height: f64) -> Self {
        Self {
            x: if width < 0.0 { x + width } else { x },
            y: if height < 0.0 { y + height } else { y },
            width: width.abs(),
            height: height.abs(),
        }
    }
}

/// One element as the phone reports it, before any mapping to Trail's vocabulary.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAxNode {
    pub object: AxpTranslationObject,
    /// Index of the parent in the walk's node list; `None` for a root.
    pub parent_index: Option<usize>,
    pub depth: usize,
    pub label: String,
    pub value: String,
    pub placeholder: String,
    pub value_description: String,
    pub identifier: String,
    /// In points, in the UI's orientation.
    pub frame: Option<IosDeviceAxFrame>,
    /// Where the app takes a touch on this element, in the space of `frame`: a row with a switch
    /// takes it on the switch, not at the middle of the row.
    pub activation_point: Option<(f64, f64)>,
    /// Raw `XCUIElementType`.
    pub automation_type: i64,
    /// Raw AXP role: opaque, kept for `platformRole` only.
    pub role: i64,
    pub traits: u64,
    /// Whether the app exposes it as an element of its own; `None` when the phone does not say.
    pub is_element: Option<bool>,
    pub is_enabled: bool,
    pub is_selected: bool,
    pub is_focused: bool,
    pub is_visible: bool,
    pub is_remote: bool,
    pub remote_pid: i64,
    pub child_count: usize,
    pub help: String,
}

impl IosDeviceAxNode {
    /// `activation_point` in Trail's vocabulary; one that is not a number gives none.
    pub fn activation_point_in_screen_points(&self) -> Option<ScreenPoint> {
        self.activation_point.and_then(|(x, y)| ScreenPoint::new(x, y).ok())
    }

    /// This node moved to another place in a grafted walk: only its parent and depth change.
    pub fn reparented(&self, parent_index: usize, depth: usize) -> Self {
        Self { parent_index: Some(parent_index), depth, ..self.clone() }
    }
}

/// An element takes the phone about 20 ms. An app that opens its edit menu takes a second or more,
/// for several seconds.
const HELD_ANSWER: Duration = Duration::from_millis(100);
/// How many elements are asked for at a time: most screens at once, and little left to wait for when
/// the time is up.
const BATCH: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosDeviceAxWalkLimits {
    pub max_nodes: usize,
    pub max_depth: usize,
    pub time_budget: Duration,
    /// How much longer the walk may take when the app holds its answers.
    pub patience: Duration,
}

impl Default for IosDeviceAxWalkLimits {
    fn default() -> Self {
        Self { max_nodes: 10_000, max_depth: 60, time_budget: Duration::from_secs(5), patience: Duration::from_secs(2) }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosDeviceAxTruncation {
    HitTestOnly,
    NodeLimit,
    DepthLimit,
    TimeBudget,
}

impl IosDeviceAxTruncation {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::HitTestOnly => "hit_test_only",
            Self::NodeLimit => "node_limit",
            Self::DepthLimit => "depth_limit",
            Self::TimeBudget => "time_budget",
        }
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAxWalk {
    pub nodes: Vec<IosDeviceAxNode>,
    pub truncation: Option<IosDeviceAxTruncation>,
    pub requests: usize,
    /// The processes of the elements found and not asked for: the walk was not told it may.
    pub foreign_processes: HashSet<i64>,
}

impl IosDeviceAxWalk {
    pub fn including_visible_hit(&self, hit: &IosDeviceAxNode) -> Self {
        let mut walk = self.clone();
        if walk.nodes.is_empty() || walk.nodes.iter().any(|node| node.object == hit.object) {
            return walk;
        }
        walk.nodes.push(hit.reparented(0, 1));
        walk.truncation = walk.truncation.or(Some(IosDeviceAxTruncation::HitTestOnly));
        walk
    }
}

/// One element's attributes and the elements under it.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDeviceAxElement {
    pub node: IosDeviceAxNode,
    pub children: Vec<AxpTranslationObject>,
}

/// What a walk read, before it is put in order.
#[derive(Default)]
struct ElementsRead {
    elements: HashMap<AxpTranslationObject, IosDeviceAxElement>,
    /// Found under an element read, and not asked for yet, each with its depth.
    waiting: VecDeque<(AxpTranslationObject, usize)>,
    /// What the points asked along with the first elements answered.
    hits: Option<Vec<Option<AxpTranslationObject>>>,
    truncation: Option<IosDeviceAxTruncation>,
    requests: usize,
    skipped_errors: usize,
    foreign_processes: HashSet<i64>,
}

fn hit_answer(answer: AxpTranslatorResponse) -> Option<AxpTranslationObject> {
    match answer.result {
        KeyedArchiveValue::Object(object) if answer.error == 0 => Some(object),
        _ => None,
    }
}

impl ElementsRead {
    fn add(
        &mut self,
        object: AxpTranslationObject,
        depth: usize,
        element: IosDeviceAxElement,
        allowed: &mut HashSet<i64>,
        found: &mut HashSet<AxpTranslationObject>,
    ) {
        if element.node.is_remote && element.node.remote_pid > 0 {
            allowed.insert(element.node.remote_pid);
        }
        self.waiting
            .extend(element.children.iter().filter(|child| found.insert(**child)).map(|child| (*child, depth + 1)));
        self.elements.insert(object, element);
    }
}

#[derive(Clone)]
pub struct IosDeviceAccessibilityReader {
    requester: Arc<dyn RemoteAxRequesting>,
}

impl IosDeviceAccessibilityReader {
    pub fn new(requester: Arc<dyn RemoteAxRequesting>) -> Self {
        Self { requester }
    }

    /// The connection the readings go through, for what asks the device something else on it.
    pub fn requester(&self) -> &Arc<dyn RemoteAxRequesting> {
        &self.requester
    }

    /// Root element of the app with process id `pid` (type 1).
    pub async fn application_root(&self, pid: i64) -> Result<AxpTranslationObject, IosDeviceAxError> {
        let response = self.requester.request(AxpTranslatorRequest::application_object(pid)).await?;
        match response.result {
            KeyedArchiveValue::Object(object) => Ok(object),
            _ => Err(IosDeviceAxReadError::NoApplicationObject { pid }.into()),
        }
    }

    /// `application_root` with its attributes. `last` is the element an earlier read found: it is
    /// asked about in the same go, and counts if it still is the application's.
    pub async fn application_element(
        &self,
        pid: i64,
        last: Option<AxpTranslationObject>,
    ) -> Result<(AxpTranslationObject, Option<IosDeviceAxElement>), IosDeviceAxError> {
        let Some(last) = last.filter(|last| last.pid == pid) else {
            let root = self.application_root(pid).await?;
            return Ok((root, self.node(root, None, 0).await?));
        };
        let requests = vec![AxpTranslatorRequest::application_object(pid), AxpTranslatorRequest::attributes(last)];
        match self.requester.request_all(requests).try_collect::<Vec<_>>().await?.as_slice() {
            [root, attributes] => match root.result {
                KeyedArchiveValue::Object(root) if root == last => {
                    Ok((root, Self::answered_node(root, attributes, None, 0)))
                }
                KeyedArchiveValue::Object(root) => Ok((root, self.node(root, None, 0).await?)),
                _ => Err(IosDeviceAxReadError::NoApplicationObject { pid }.into()),
            },
            _ => Err(IosDeviceAxReadError::NoApplicationObject { pid }.into()),
        }
    }

    /// The attributes of one element (type 5), `None` when the phone answers with an error or no
    /// dictionary.
    pub async fn node(
        &self,
        object: AxpTranslationObject,
        parent_index: Option<usize>,
        depth: usize,
    ) -> Result<Option<IosDeviceAxElement>, IosDeviceAxError> {
        let response = self.requester.request(AxpTranslatorRequest::attributes(object)).await?;
        Ok(Self::answered_node(object, &response, parent_index, depth))
    }

    fn answered_node(
        object: AxpTranslationObject,
        response: &AxpTranslatorResponse,
        parent_index: Option<usize>,
        depth: usize,
    ) -> Option<IosDeviceAxElement> {
        let of_this_object = response.object.is_none_or(|answered| answered == object);
        (response.error == 0 && of_this_object && matches!(response.result, KeyedArchiveValue::Dictionary(_)))
            .then(|| Self::make_node(object, &response.result, parent_index, depth))
    }

    /// `node` for several elements at once, in their order. Their depths and parents are the
    /// caller's to know.
    pub async fn nodes(
        &self,
        objects: &[AxpTranslationObject],
    ) -> Result<Vec<Option<IosDeviceAxElement>>, IosDeviceAxError> {
        let requests = objects.iter().map(|object| AxpTranslatorRequest::attributes(*object)).collect();
        let answers: Vec<_> = self.requester.request_all(requests).try_collect().await?;
        let read = |(object, answer): (&AxpTranslationObject, &AxpTranslatorResponse)| {
            Self::answered_node(*object, answer, None, 0)
        };
        Ok(objects.iter().zip(&answers).map(read).collect())
    }

    /// Pre-order walk of `root`, children in navigation order. `allowed_pids` is the starting set
    /// of processes the walk may ask about; it grows with the `remotePID` of the elements read of an
    /// allowed process.
    pub async fn walk(
        &self,
        root: AxpTranslationObject,
        allowed_pids: &HashSet<i64>,
        limits: IosDeviceAxWalkLimits,
        root_read: Option<IosDeviceAxElement>,
    ) -> Result<IosDeviceAxWalk, IosDeviceAxError> {
        Ok(self.walk_and_hit(root, allowed_pids, limits, root_read, &[]).await?.0)
    }

    /// `walk`, and what `hit_objects` answers at `points`, asked for along with the elements.
    pub async fn walk_and_hit(
        &self,
        root: AxpTranslationObject,
        allowed_pids: &HashSet<i64>,
        limits: IosDeviceAxWalkLimits,
        root_read: Option<IosDeviceAxElement>,
        points: &[(f64, f64)],
    ) -> Result<(IosDeviceAxWalk, Vec<Option<AxpTranslationObject>>), IosDeviceAxError> {
        let started = Instant::now();
        let mut read = self.read_elements(root, allowed_pids, limits, root_read, points).await?;
        let hits = match read.hits.take() {
            Some(hits) => hits,
            None => self.hit_objects(points).await?,
        };
        let mut truncation = read.truncation;
        let mut stack: Vec<(AxpTranslationObject, Option<usize>, usize)> = vec![(root, None, 0)];
        let mut nodes: Vec<IosDeviceAxNode> = Vec::with_capacity(read.elements.len());
        while let Some((object, parent, depth)) = stack.pop() {
            // Each element once, where the walk first meets it.
            let Some(element) = read.elements.remove(&object) else { continue };
            if depth > limits.max_depth {
                truncation = truncation.or(Some(IosDeviceAxTruncation::DepthLimit));
                continue;
            }
            nodes.push(IosDeviceAxNode { parent_index: parent, depth, ..element.node });
            let index = nodes.len() - 1;
            stack.extend(element.children.into_iter().rev().map(|child| (child, Some(index), depth + 1)));
        }
        LOG.debug(
            "remote AX walk finished",
            &[
                ("nodes", LogValue::public(nodes.len())),
                ("requests", LogValue::public(read.requests)),
                ("skippedErrors", LogValue::public(read.skipped_errors)),
                ("notAsked", LogValue::public(read.waiting.len())),
                ("ms", LogValue::public(started.elapsed().as_millis())),
            ],
        );
        let walk =
            IosDeviceAxWalk { nodes, truncation, requests: read.requests, foreign_processes: read.foreign_processes };
        Ok((walk, hits))
    }

    /// Every element under `root`, the nearest to it first and many at a time.
    async fn read_elements(
        &self,
        root: AxpTranslationObject,
        allowed_pids: &HashSet<i64>,
        limits: IosDeviceAxWalkLimits,
        root_read: Option<IosDeviceAxElement>,
        points: &[(f64, f64)],
    ) -> Result<ElementsRead, IosDeviceAxError> {
        let started = Instant::now();
        let mut allowed = allowed_pids.clone();
        allowed.insert(root.pid);
        let mut read = ElementsRead::default();
        let mut found = HashSet::from([root]);
        let mut held = Duration::ZERO;
        match root_read {
            Some(element) => read.add(root, 0, element, &mut allowed, &mut found),
            None => read.waiting.push_back((root, 0)),
        }
        loop {
            let room = limits.max_nodes.saturating_sub(read.elements.len());
            if room == 0 && !read.waiting.is_empty() {
                read.truncation = Some(IosDeviceAxTruncation::NodeLimit);
                return Ok(read);
            }
            let mut batch = Vec::new();
            let mut foreign = VecDeque::new();
            while batch.len() < BATCH.min(room)
                && let Some((object, depth)) = read.waiting.pop_front()
            {
                if depth > limits.max_depth {
                    read.truncation = read.truncation.or(Some(IosDeviceAxTruncation::DepthLimit));
                } else if !allowed.contains(&object.pid) {
                    foreign.push_back((object, depth));
                } else {
                    batch.push((object, depth));
                }
            }
            read.waiting.extend(foreign);
            if batch.is_empty() {
                // What is left belongs to processes no element read points at.
                read.foreign_processes = read.waiting.iter().map(|(object, _)| object.pid).collect();
                return Ok(read);
            }
            let points = if read.hits.is_none() { points } else { &[] };
            let hit_tests = points.iter().map(|(x, y)| AxpTranslatorRequest::hit_test(*x, *y));
            let elements = batch.iter().map(|(object, _)| AxpTranslatorRequest::attributes(*object));
            let mut asked = Instant::now();
            let mut answers = self.requester.request_all(hit_tests.chain(elements).collect());
            if !points.is_empty() {
                read.hits = Some(answers.by_ref().take(points.len()).map_ok(hit_answer).try_collect().await?);
            }
            for (object, depth) in batch {
                if started.elapsed() >= limits.time_budget + held.min(limits.patience) {
                    read.truncation = Some(IosDeviceAxTruncation::TimeBudget);
                    return Ok(read);
                }
                read.requests += 1;
                let answer = answers.next().await.unwrap_or_else(|| Err(RemoteAxError::Closed("closed".into())))?;
                let answered = asked.elapsed();
                if answered >= HELD_ANSWER {
                    held += answered;
                }
                asked = Instant::now();
                match Self::answered_node(object, &answer, None, depth) {
                    Some(element) => read.add(object, depth, element, &mut allowed, &mut found),
                    None => read.skipped_errors += 1,
                }
            }
        }
    }

    /// The element at a point (type 6), in the UI's coordinate space, with its attributes. The hit
    /// element may belong to any process drawing at that point; the caller decides whether it
    /// counts.
    pub async fn hit_test(&self, x: f64, y: f64) -> Result<Option<IosDeviceAxNode>, IosDeviceAxError> {
        let Some(object) = self.hit_object(x, y).await? else { return Ok(None) };
        Ok(self.node(object, None, 0).await?.map(|read| read.node))
    }

    pub async fn hit_object(&self, x: f64, y: f64) -> Result<Option<AxpTranslationObject>, IosDeviceAxError> {
        Ok(self.hit_objects(&[(x, y)]).await?.pop().flatten())
    }

    /// `hit_object` for several points at once, in their order.
    pub async fn hit_objects(
        &self,
        points: &[(f64, f64)],
    ) -> Result<Vec<Option<AxpTranslationObject>>, IosDeviceAxError> {
        if points.is_empty() {
            return Ok(Vec::new());
        }
        let requests = points.iter().map(|(x, y)| AxpTranslatorRequest::hit_test(*x, *y)).collect();
        Ok(self.requester.request_all(requests).map_ok(hit_answer).try_collect().await?)
    }

    /// Maps one answer of attributes.
    pub fn make_node(
        object: AxpTranslationObject,
        attributes: &KeyedArchiveValue,
        parent_index: Option<usize>,
        depth: usize,
    ) -> IosDeviceAxElement {
        let text = |attribute| attributes.value_for(attribute).map(KeyedArchiveValue::text).unwrap_or_default();
        let flag = |attribute, fallback| {
            attributes.value_for(attribute).and_then(KeyedArchiveValue::bool_value).unwrap_or(fallback)
        };
        let integer = |attribute| attributes.value_for(attribute).and_then(KeyedArchiveValue::integer_value);
        let child_list: &[KeyedArchiveValue] =
            match (attributes.value_for(AxpAttribute::NavigationOrder), attributes.value_for(AxpAttribute::Children)) {
                (Some(KeyedArchiveValue::Array(order)), _) => order,
                (_, Some(KeyedArchiveValue::Array(plain))) => plain,
                _ => &[],
            };
        let children: Vec<AxpTranslationObject> = child_list
            .iter()
            .filter_map(|child| match child {
                KeyedArchiveValue::Object(child) => Some(*child),
                _ => None,
            })
            .collect();
        let frame = match attributes.value_for(AxpAttribute::Frame) {
            Some(KeyedArchiveValue::Rect { x, y, width, height }) => {
                Some(IosDeviceAxFrame::new(*x, *y, *width, *height))
            }
            _ => None,
        };
        let node = IosDeviceAxNode {
            object,
            parent_index,
            depth,
            label: text(AxpAttribute::Label),
            value: text(AxpAttribute::Value),
            placeholder: text(AxpAttribute::Placeholder),
            value_description: text(AxpAttribute::ValueDescription),
            identifier: text(AxpAttribute::Identifier),
            frame,
            activation_point: match attributes.value_for(AxpAttribute::ActivationPoint) {
                Some(KeyedArchiveValue::Point { x, y }) => Some((*x, *y)),
                _ => None,
            },
            automation_type: integer(AxpAttribute::AutomationType).unwrap_or(0),
            role: integer(AxpAttribute::Role).unwrap_or(0),
            traits: attributes.value_for(AxpAttribute::Traits).and_then(KeyedArchiveValue::unsigned_value).unwrap_or(0),
            is_element: attributes.value_for(AxpAttribute::IsElement).and_then(KeyedArchiveValue::bool_value),
            is_enabled: flag(AxpAttribute::IsEnabled, true),
            is_selected: flag(AxpAttribute::IsSelected, false),
            is_focused: flag(AxpAttribute::IsFocused, false),
            is_visible: flag(AxpAttribute::IsVisible, true),
            is_remote: flag(AxpAttribute::IsRemote, false),
            remote_pid: integer(AxpAttribute::RemotePid).unwrap_or(0),
            child_count: children.len(),
            help: text(AxpAttribute::Help),
        };
        IosDeviceAxElement { node, children }
    }
}
