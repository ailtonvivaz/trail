//! Reads the accessibility tree of the apps on screen, one element per request.
//!
//! It only ever asks about processes it was told about: the app on screen, the web content processes
//! that app points at (`remotePID`), and explicitly named roots such as the SpringBoard. Asking a
//! background process freezes the phone's `axauditd` for everybody, so any other process is skipped,
//! never requested.
//!
//! Logging carries counts, pids, types and times, never labels, values or identifiers.

use std::collections::HashSet;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use tokio::time::Instant;
use trail_logging::{Area, LogValue, Logger};

use crate::axp_messages::{AxpAttribute, AxpTranslationObject, AxpTranslatorRequest, AxpTranslatorResponse};
use crate::ios_device_ax_error::{IosDeviceAxError, IosDeviceAxReadError};
use crate::keyed_archive::KeyedArchiveValue;
use crate::remote_ax_client::{RemoteAxClient, RemoteAxError};

static LOG: Logger = Logger::new(Area::Ios, "device-ax-reader");

/// What the reader needs from the connection: one request, one answer. `RemoteAxClient` is it;
/// tests use a fake.
#[async_trait]
pub trait RemoteAxRequesting: Send + Sync {
    async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError>;
}

#[async_trait]
impl RemoteAxRequesting for RemoteAxClient {
    async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError> {
        RemoteAxClient::request(self, request).await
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
    /// Raw `XCUIElementType`.
    pub automation_type: i64,
    /// Raw AXP role: opaque, kept for `platformRole` only.
    pub role: i64,
    pub traits: u64,
    pub is_element: bool,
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
    /// This node moved to another place in a grafted walk: only its parent and depth change.
    pub fn reparented(&self, parent_index: usize, depth: usize) -> Self {
        Self { parent_index: Some(parent_index), depth, ..self.clone() }
    }
}

/// An element takes the phone about 20 ms. An app that opens its edit menu takes a second or more,
/// for several seconds.
const HELD_ANSWER: Duration = Duration::from_millis(100);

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

    /// The attributes of one element (type 5), `None` when the phone answers with an error or no
    /// dictionary.
    pub async fn node(
        &self,
        object: AxpTranslationObject,
        parent_index: Option<usize>,
        depth: usize,
    ) -> Result<Option<IosDeviceAxElement>, IosDeviceAxError> {
        let response = self.requester.request(AxpTranslatorRequest::attributes(object)).await?;
        if response.error != 0
            || response.object.is_some_and(|answered| answered != object)
            || !matches!(response.result, KeyedArchiveValue::Dictionary(_))
        {
            return Ok(None);
        }
        Ok(Some(Self::make_node(object, &response.result, parent_index, depth)))
    }

    /// Pre-order walk of `root`, children in navigation order. `allowed_pids` is the starting set
    /// of processes the walk may ask about; it grows with the `remotePID` of visited nodes of an
    /// allowed process.
    pub async fn walk(
        &self,
        root: AxpTranslationObject,
        allowed_pids: &HashSet<i64>,
        limits: IosDeviceAxWalkLimits,
        mut root_read: Option<IosDeviceAxElement>,
    ) -> Result<IosDeviceAxWalk, IosDeviceAxError> {
        let mut allowed = allowed_pids.clone();
        allowed.insert(root.pid);
        let started = Instant::now();
        let mut stack: Vec<(AxpTranslationObject, Option<usize>, usize)> = vec![(root, None, 0)];
        let mut seen = HashSet::new();
        let mut nodes: Vec<IosDeviceAxNode> = Vec::new();
        let mut truncation = None;
        let mut requests = 0usize;
        let mut held = Duration::ZERO;
        let mut skipped_errors = 0usize;
        let mut skipped_foreign = 0usize;
        while let Some((object, parent, depth)) = stack.pop() {
            if !allowed.contains(&object.pid) {
                skipped_foreign += 1;
                continue;
            }
            if !seen.insert(object) {
                continue;
            }
            if depth > limits.max_depth {
                truncation = truncation.or(Some(IosDeviceAxTruncation::DepthLimit));
                continue;
            }
            if nodes.len() >= limits.max_nodes {
                truncation = Some(IosDeviceAxTruncation::NodeLimit);
                break;
            }
            if started.elapsed() >= limits.time_budget + held.min(limits.patience) {
                truncation = Some(IosDeviceAxTruncation::TimeBudget);
                break;
            }
            let cached = if depth == 0 { root_read.take() } else { None };
            let read = match cached {
                Some(read) => Some(read),
                None => {
                    requests += 1;
                    let asked = Instant::now();
                    let read = self.node(object, parent, depth).await?;
                    let answered = asked.elapsed();
                    if answered >= HELD_ANSWER {
                        held += answered;
                    }
                    read
                }
            };
            let Some(read) = read else {
                skipped_errors += 1;
                continue;
            };
            if read.node.is_remote && read.node.remote_pid > 0 {
                allowed.insert(read.node.remote_pid);
            }
            nodes.push(read.node);
            let index = nodes.len() - 1;
            for child in read.children.into_iter().rev() {
                stack.push((child, Some(index), depth + 1));
            }
        }
        LOG.debug(
            "remote AX walk finished",
            &[
                ("nodes", LogValue::public(nodes.len())),
                ("requests", LogValue::public(requests)),
                ("skippedErrors", LogValue::public(skipped_errors)),
                ("skippedForeign", LogValue::public(skipped_foreign)),
            ],
        );
        Ok(IosDeviceAxWalk { nodes, truncation, requests })
    }

    /// The element at a point (type 6), in the UI's coordinate space, with its attributes. The hit
    /// element may belong to any process drawing at that point; the caller decides whether it
    /// counts.
    pub async fn hit_test(&self, x: f64, y: f64) -> Result<Option<IosDeviceAxNode>, IosDeviceAxError> {
        let Some(object) = self.hit_object(x, y).await? else { return Ok(None) };
        Ok(self.node(object, None, 0).await?.map(|read| read.node))
    }

    pub async fn hit_object(&self, x: f64, y: f64) -> Result<Option<AxpTranslationObject>, IosDeviceAxError> {
        let response = self.requester.request(AxpTranslatorRequest::hit_test(x, y)).await?;
        Ok(match response.result {
            KeyedArchiveValue::Object(object) if response.error == 0 => Some(object),
            _ => None,
        })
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
            automation_type: integer(AxpAttribute::AutomationType).unwrap_or(0),
            role: integer(AxpAttribute::Role).unwrap_or(0),
            traits: attributes.value_for(AxpAttribute::Traits).and_then(KeyedArchiveValue::unsigned_value).unwrap_or(0),
            is_element: flag(AxpAttribute::IsElement, false),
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
