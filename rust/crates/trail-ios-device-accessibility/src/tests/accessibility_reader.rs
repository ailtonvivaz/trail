use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use futures_util::stream::{self, BoxStream, StreamExt as _};

use super::remote_ax_fixture::RemoteAxFixture;
use crate::*;

/// Serves attribute answers for a synthetic tree and records which pids were asked about.
#[derive(Default)]
struct FakeAxTree {
    state: Mutex<TreeState>,
}

#[derive(Default)]
struct TreeState {
    attributes: HashMap<AxpTranslationObject, KeyedArchiveValue>,
    asked: Vec<i64>,
    /// How many requests went out at each time.
    together: Vec<usize>,
    hit: Option<AxpTranslationObject>,
    app_roots: HashMap<i64, AxpTranslationObject>,
    /// How long each answer takes, in order; none once they run out.
    delays: VecDeque<Duration>,
}

fn object(id: u64) -> AxpTranslationObject {
    object_of(id, 10)
}

fn object_of(id: u64, pid: i64) -> AxpTranslationObject {
    AxpTranslationObject { pid, object_id: id, is_application_element: false }
}

#[derive(Default)]
struct Element {
    label: String,
    frame: Option<(f64, f64, f64, f64)>,
    activation_point: Option<(f64, f64)>,
    children: Vec<AxpTranslationObject>,
    automation_type: Option<i64>,
    traits: u64,
    remote_pid: Option<i64>,
}

impl FakeAxTree {
    fn add(&self, object: AxpTranslationObject, element: Element) {
        let entry = |attribute: AxpAttribute, value| {
            KeyedArchiveEntry::new(KeyedArchiveValue::Integer(attribute.raw_value()), value)
        };
        let children = element.children.into_iter().map(KeyedArchiveValue::Object).collect();
        let mut entries = vec![
            entry(AxpAttribute::Label, KeyedArchiveValue::String(element.label)),
            entry(AxpAttribute::AutomationType, KeyedArchiveValue::Integer(element.automation_type.unwrap_or(1))),
            entry(AxpAttribute::Traits, KeyedArchiveValue::Integer(element.traits as i64)),
            entry(AxpAttribute::IsElement, KeyedArchiveValue::Bool(true)),
            entry(AxpAttribute::NavigationOrder, KeyedArchiveValue::Array(children)),
        ];
        if let Some((x, y, width, height)) = element.frame {
            entries.push(entry(AxpAttribute::Frame, KeyedArchiveValue::Rect { x, y, width, height }));
        }
        if let Some((x, y)) = element.activation_point {
            entries.push(entry(AxpAttribute::ActivationPoint, KeyedArchiveValue::Point { x, y }));
        }
        if let Some(pid) = element.remote_pid {
            entries.push(entry(AxpAttribute::IsRemote, KeyedArchiveValue::Bool(true)));
            entries.push(entry(AxpAttribute::RemotePid, KeyedArchiveValue::Integer(pid)));
        }
        self.state.lock().unwrap().attributes.insert(object, KeyedArchiveValue::Dictionary(entries));
    }

    fn asked_pids(&self) -> Vec<i64> {
        self.state.lock().unwrap().asked.clone()
    }
}

#[async_trait]
impl RemoteAxRequesting for FakeAxTree {
    async fn request(&self, request: AxpTranslatorRequest) -> Result<AxpTranslatorResponse, RemoteAxError> {
        let delay = self.state.lock().unwrap().delays.pop_front();
        tokio::time::sleep(delay.unwrap_or_default()).await;
        let mut state = self.state.lock().unwrap();
        let mut response = AxpTranslatorResponse {
            request_type: request.request_type.raw_value(),
            attribute: 0,
            notification: 0,
            error: 0,
            object: None,
            result: KeyedArchiveValue::Null,
        };
        match (request.request_type, request.object) {
            (AxpRequestType::Attributes, Some(object)) => {
                state.asked.push(object.pid);
                response.object = Some(object);
                match state.attributes.get(&object) {
                    Some(attributes) => response.result = attributes.clone(),
                    None => response.error = 1,
                }
            }
            (AxpRequestType::HitTest, _) => {
                response.result = state.hit.map_or(KeyedArchiveValue::Null, KeyedArchiveValue::Object);
            }
            (AxpRequestType::ApplicationObject, _) => {
                let pid = request
                    .parameters
                    .as_ref()
                    .and_then(|parameters| parameters.value_for_string_key("pid"))
                    .and_then(KeyedArchiveValue::integer_value)
                    .unwrap_or(0);
                response.result =
                    state.app_roots.get(&pid).copied().map_or(KeyedArchiveValue::Null, KeyedArchiveValue::Object);
            }
            _ => response.error = 1,
        }
        Ok(response)
    }

    fn request_all(
        &self,
        requests: Vec<AxpTranslatorRequest>,
    ) -> BoxStream<'_, Result<AxpTranslatorResponse, RemoteAxError>> {
        self.state.lock().unwrap().together.push(requests.len());
        stream::iter(requests).then(|request| self.request(request)).boxed()
    }
}

fn tree() -> (Arc<FakeAxTree>, IosDeviceAccessibilityReader) {
    let tree = Arc::new(FakeAxTree::default());
    let reader = IosDeviceAccessibilityReader::new(tree.clone());
    (tree, reader)
}

async fn walk(
    reader: &IosDeviceAccessibilityReader,
    root: AxpTranslationObject,
    limits: IosDeviceAxWalkLimits,
) -> IosDeviceAxWalk {
    reader.walk(root, &HashSet::new(), limits, None).await.unwrap()
}

fn labels(walk: &IosDeviceAxWalk) -> Vec<&str> {
    walk.nodes.iter().map(|node| node.label.as_str()).collect()
}

#[tokio::test]
async fn walk_is_pre_order_by_navigation_order_with_frames_and_flags() {
    let (tree, reader) = tree();
    let (root, a, b, c) = (object(1), object(2), object(3), object(4));
    tree.add(root, Element { label: "root".into(), children: vec![a, b], ..Element::default() });
    tree.add(
        a,
        Element {
            label: "a".into(),
            frame: Some((0.0, 10.0, 100.0, 20.0)),
            activation_point: Some((90.0, 20.0)),
            children: vec![c],
            automation_type: Some(9),
            ..Element::default()
        },
    );
    tree.add(c, Element { label: "c".into(), ..Element::default() });
    tree.add(b, Element { label: "b".into(), ..Element::default() });
    let walk = walk(&reader, root, IosDeviceAxWalkLimits::default()).await;
    assert_eq!(labels(&walk), ["root", "a", "c", "b"]);
    assert_eq!(walk.nodes.iter().map(|node| node.depth).collect::<Vec<_>>(), [0, 1, 2, 1]);
    assert_eq!(walk.nodes[2].parent_index, Some(1));
    assert_eq!(walk.nodes[1].frame, Some(IosDeviceAxFrame::new(0.0, 10.0, 100.0, 20.0)));
    assert_eq!(walk.nodes[1].activation_point, Some((90.0, 20.0)));
    assert_eq!(walk.nodes[2].activation_point, None);
    assert_eq!(walk.nodes[1].automation_type, 9);
    assert_eq!(walk.truncation, None);
}

#[tokio::test]
async fn elements_go_out_together_and_the_points_with_the_first_ones() {
    let (tree, reader) = tree();
    let (root, group) = (object(1), object(2));
    let (inner, outer): (Vec<_>, Vec<_>) = ((10..15).map(object).collect(), (20..23).map(object).collect());
    let children = [vec![group], outer.clone()].concat();
    tree.add(root, Element { label: "root".into(), children, ..Element::default() });
    tree.add(group, Element { label: "group".into(), children: inner.clone(), ..Element::default() });
    for object in inner.iter().chain(&outer) {
        tree.add(*object, Element { label: object.object_id.to_string(), ..Element::default() });
    }
    tree.state.lock().unwrap().hit = Some(group);

    let limits = IosDeviceAxWalkLimits::default();
    let points = [(1.0, 2.0), (3.0, 4.0)];
    let (walk, hits) = reader.walk_and_hit(root, &HashSet::new(), limits, None, &points).await.unwrap();

    assert_eq!(labels(&walk), ["root", "group", "10", "11", "12", "13", "14", "20", "21", "22"]);
    assert_eq!(hits, [Some(group); 2]);
    assert_eq!(tree.state.lock().unwrap().together, [2 + 1, 1 + 3, 5]);
}

#[tokio::test]
async fn a_foreign_process_is_never_asked_about() {
    let (tree, reader) = tree();
    let (root, own, foreign) = (object(1), object(2), object_of(3, 99));
    tree.add(root, Element { children: vec![own, foreign], ..Element::default() });
    tree.add(own, Element::default());
    tree.add(foreign, Element { label: "secret".into(), ..Element::default() });
    let walk = walk(&reader, root, IosDeviceAxWalkLimits::default()).await;
    assert_eq!(walk.nodes.len(), 2);
    assert!(!tree.asked_pids().contains(&99));
    assert_eq!(walk.foreign_processes, HashSet::from([99]));
}

#[tokio::test]
async fn a_remote_pid_named_by_an_allowed_node_becomes_allowed() {
    let (tree, reader) = tree();
    let (root, web, inner) = (object(1), object(2), object_of(3, 55));
    tree.add(root, Element { children: vec![web], ..Element::default() });
    tree.add(web, Element { children: vec![inner], remote_pid: Some(55), ..Element::default() });
    tree.add(inner, Element { label: "inner".into(), ..Element::default() });
    let walk = walk(&reader, root, IosDeviceAxWalkLimits::default()).await;
    assert_eq!(labels(&walk), ["", "", "inner"]);
    assert!(tree.asked_pids().contains(&55));
}

#[tokio::test]
async fn limits_truncate_with_a_reason() {
    let (tree, reader) = tree();
    let root = object(1);
    let children: Vec<_> = (2..=20).map(object).collect();
    tree.add(root, Element { children: children.clone(), ..Element::default() });
    for child in children {
        tree.add(child, Element::default());
    }
    let capped = walk(&reader, root, IosDeviceAxWalkLimits { max_nodes: 5, ..Default::default() }).await;
    assert_eq!(capped.nodes.len(), 5);
    assert_eq!(capped.truncation, Some(IosDeviceAxTruncation::NodeLimit));
    let shallow = walk(&reader, root, IosDeviceAxWalkLimits { max_depth: 0, ..Default::default() }).await;
    assert_eq!(shallow.nodes.len(), 1);
    assert_eq!(shallow.truncation, Some(IosDeviceAxTruncation::DepthLimit));
}

#[tokio::test(start_paused = true)]
async fn an_app_that_holds_its_answers_gets_more_time_and_a_large_screen_does_not() {
    let children: Vec<_> = (2..=400).map(object).collect();
    let slow = |milliseconds: &[u64]| milliseconds.iter().copied().map(Duration::from_millis).collect();
    let usual = 20;
    // What an iPhone answered while the edit menu opened, and then at its usual pace.
    let opening_a_menu: Vec<_> = [1_600, 1_000, 700, 700, 700, 600].into_iter().chain([usual; 34]).collect();
    let never_ending = vec![700; 40];
    for (count, delays, truncation) in [
        (39, opening_a_menu, None),
        (39, never_ending, Some(IosDeviceAxTruncation::TimeBudget)),
        (399, vec![usual; 400], Some(IosDeviceAxTruncation::TimeBudget)),
    ] {
        let (tree, reader) = tree();
        let children = &children[..count];
        tree.add(object(1), Element { children: children.to_vec(), ..Element::default() });
        for child in children {
            tree.add(*child, Element::default());
        }
        tree.state.lock().unwrap().delays = slow(&delays);
        let read = walk(&reader, object(1), IosDeviceAxWalkLimits::default()).await;
        assert_eq!((read.truncation, read.nodes.len() == count + 1), (truncation, truncation.is_none()));
    }
}

#[tokio::test]
async fn a_cycle_in_the_tree_is_walked_once() {
    let (tree, reader) = tree();
    let (root, a) = (object(1), object(2));
    tree.add(root, Element { children: vec![a], ..Element::default() });
    tree.add(a, Element { children: vec![root], ..Element::default() });
    assert_eq!(walk(&reader, root, IosDeviceAxWalkLimits::default()).await.nodes.len(), 2);
}

#[tokio::test]
async fn an_element_the_phone_refuses_is_skipped() {
    let (tree, reader) = tree();
    let (root, gone) = (object(1), object(2));
    tree.add(root, Element { children: vec![gone], ..Element::default() });
    assert_eq!(walk(&reader, root, IosDeviceAxWalkLimits::default()).await.nodes.len(), 1);
}

#[tokio::test]
async fn the_element_of_an_application_is_read_again_in_one_go() {
    let (tree, reader) = tree();
    let (before, now) = (object(1), object(2));
    for (root, label) in [(before, "before"), (now, "now")] {
        tree.add(root, Element { label: label.into(), ..Element::default() });
    }
    // Known from an earlier reading, never read, replaced since then, of an earlier process.
    for (root, last, together) in [
        (before, Some(before), vec![2]),
        (before, None, vec![]),
        (now, Some(before), vec![2]),
        (now, Some(object_of(1, 9)), vec![]),
    ] {
        tree.state.lock().unwrap().app_roots.insert(10, root);
        tree.state.lock().unwrap().together.clear();
        let (found, element) = reader.application_element(10, last).await.unwrap();
        let label = if root == before { "before" } else { "now" };
        assert_eq!((found, element.unwrap().node.label.as_str()), (root, label));
        assert_eq!(tree.state.lock().unwrap().together, together);
    }
}

#[tokio::test]
async fn application_root_and_hit_test() {
    let (tree, reader) = tree();
    let (root, target) = (object(1), object(7));
    tree.state.lock().unwrap().app_roots.insert(10, root);
    tree.add(target, Element { label: "target".into(), frame: Some((1.0, 2.0, 3.0, 4.0)), ..Element::default() });
    tree.state.lock().unwrap().hit = Some(target);
    assert_eq!(reader.application_root(10).await.unwrap(), root);
    assert_eq!(reader.application_root(11).await, Err(IosDeviceAxReadError::NoApplicationObject { pid: 11 }.into()));
    assert_eq!(reader.hit_test(5.0, 5.0).await.unwrap().map(|node| node.label), Some("target".to_owned()));
    tree.state.lock().unwrap().hit = None;
    assert_eq!(reader.hit_test(5.0, 5.0).await.unwrap(), None);
}

#[tokio::test]
async fn a_recorded_settings_tree_walks_into_real_nodes() {
    let fixture = RemoteAxFixture::settings_accessibility();
    let mut decoder = DtxStreamDecoder::new();
    let mut attributes = HashMap::new();
    let mut app = None;
    for entry in fixture.entries("rx") {
        for message in decoder.feed(&fixture.bytes(entry)).unwrap() {
            if message.selector().as_deref() != Some("processDataFromRemoteDevice:") {
                continue;
            }
            let Some(response) = message.arguments.first().and_then(|bytes| AxpCodec::decode_remote_payload(bytes))
            else {
                continue;
            };
            let Some(KeyedArchiveValue::Array(list)) = response.result.value_for_string_key("treeDump") else {
                continue;
            };
            for item in list {
                let KeyedArchiveValue::Response(inner) = item else { continue };
                if inner.request_type == AxpRequestType::FrontmostApplication.raw_value()
                    && let KeyedArchiveValue::Object(object) = &inner.result
                {
                    app = Some(*object);
                }
                if inner.request_type == AxpRequestType::Attributes.raw_value()
                    && let Some(object) = inner.object
                {
                    attributes.insert(object, inner.result.clone());
                }
            }
        }
    }
    let (tree, reader) = tree();
    for (object, result) in attributes {
        let parsed = IosDeviceAccessibilityReader::make_node(object, &result, None, 0);
        let node = parsed.node;
        tree.add(
            object,
            Element {
                label: node.label,
                frame: node.frame.map(|frame| (frame.x, frame.y, frame.width, frame.height)),
                activation_point: node.activation_point,
                children: parsed.children,
                automation_type: Some(node.automation_type),
                traits: node.traits,
                remote_pid: None,
            },
        );
    }
    let walk = walk(&reader, app.unwrap(), IosDeviceAxWalkLimits::default()).await;
    assert!(walk.nodes.len() > 3);
    assert!(walk.nodes.iter().any(|node| !node.label.is_empty() && node.frame.is_some()));
}
