//! Filling a field of a physical iPhone, over a scripted accessibility service.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use trail_base::testing::FakeRuntimeClock;
use trail_base::{RuntimeClock as _, TrailErrorCode, TrailResult};
use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_device_contracts::{IosDeviceKeyMap, IosDeviceTouchPhase};
use trail_ios_shared::IosAutomationElementType;
use trail_runtime::{
    DeviceSessionConnection as _, ElementSignature, ElementTarget, ElementTargetSelectors, GroundedElement,
    InputConnection as _, InputDuration, InputKey, NormalizedPoint, PerceptionOutputConnection as _, PerceptionRequest,
    PerceptionRole, PhysicalInputAction, PlatformActionResult, PlatformElementInputAction, PlatformInputAction,
    PlatformInputActionRequest, ScreenPoint, ScreenRect,
};

use super::fake_phone::{APP, FakePhone, ROOT};

const PLACEHOLDER: &str = "Name";
/// `UIAccessibilityTraitIsEditing`.
const EDITING: u64 = 1 << 21;
const FIELD: u64 = 2;
const OTHER_FIELD: u64 = 3;
const FOREIGN_PROCESS: i64 = 77;
const WRAPPER: u64 = 4;

/// Which field takes the keyboard.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Focus {
    AlreadyThere,
    OnTouch,
    /// The field answers twice after the touch before it says it is being edited.
    Late,
    OnAnotherField,
}

/// An app with two fields, the first one holding `text`.
struct Rig {
    phone: FakePhone,
    text: Arc<Mutex<String>>,
    role: PerceptionRole,
}

fn text_field(identifier: &str, y: f64) -> FakeRemoteAxElement {
    FakeRemoteAxElement {
        identifier: identifier.to_owned(),
        frame: Some((20.0, y, 300.0, 40.0)),
        automation_type: IosAutomationElementType::TextField.raw_value(),
        ..FakeRemoteAxElement::default()
    }
}

fn field_target() -> TrailResult<ElementTarget> {
    ElementTarget::new(ElementTargetSelectors {
        accessibility_identifier: Some("name".to_owned()),
        ..ElementTargetSelectors::default()
    })
}

impl Rig {
    fn new(text: &str, focus: Focus) -> Self {
        let phone = FakePhone::new(vec![FIELD, OTHER_FIELD]);
        phone.ax.set_hit(Some(Arc::new(|_, _| Some(FIELD))));
        let text = Arc::new(Mutex::new(text.to_owned()));
        let editing = |holds: Arc<dyn Fn() -> bool + Send + Sync>| -> Option<Arc<dyn Fn() -> u64 + Send + Sync>> {
            Some(Arc::new(move || if holds() { EDITING } else { 0 }))
        };
        let touches = phone.generation.touches.clone();
        let answers = AtomicUsize::new(0);
        phone.ax.add(
            FIELD,
            FakeRemoteAxElement {
                placeholder: PLACEHOLDER.to_owned(),
                // An empty field answers its placeholder.
                value_provider: Some(Arc::new({
                    let text = text.clone();
                    move || {
                        Some(text.lock().unwrap().clone()).filter(|text| !text.is_empty()).unwrap_or(PLACEHOLDER.into())
                    }
                })),
                set_value: Some(Arc::new({
                    let text = text.clone();
                    move |value| {
                        *text.lock().unwrap() = value.to_owned();
                        true
                    }
                })),
                traits_provider: editing(Arc::new(move || match focus {
                    Focus::AlreadyThere => true,
                    Focus::OnTouch => touches.load(Ordering::SeqCst) > 0,
                    Focus::Late => touches.load(Ordering::SeqCst) > 0 && answers.fetch_add(1, Ordering::SeqCst) >= 2,
                    Focus::OnAnotherField => false,
                })),
                ..text_field("name", 300.0)
            },
        );
        phone.ax.add(
            OTHER_FIELD,
            FakeRemoteAxElement {
                traits_provider: editing(Arc::new(move || focus == Focus::OnAnotherField)),
                ..text_field("email", 360.0)
            },
        );
        Self { phone, text, role: PerceptionRole::TextField }
    }

    /// Elements under one another deeper than a reading goes: every tree is cut short.
    fn with_a_tree_cut_short(self) -> Self {
        for id in 100..170 {
            self.phone.ax.add(id, FakeRemoteAxElement { children: vec![id + 1], ..FakeRemoteAxElement::default() });
        }
        self.phone.ax.update(ROOT, |root| root.children.push(100));
        self
    }

    /// The field holds several lines: it sits in an element of its size that the tree leaves out and
    /// a hit test answers.
    fn with_several_lines(mut self) -> Self {
        self.role = PerceptionRole::TextArea;
        self.phone.ax.update(FIELD, |field| field.automation_type = IosAutomationElementType::TextView.raw_value());
        let wrapper = FakeRemoteAxElement { frame: Some((20.0, 300.0, 300.0, 40.0)), ..FakeRemoteAxElement::default() };
        self.phone.ax.add(WRAPPER, wrapper);
        self.phone.ax.set_hit(Some(Arc::new(|_, _| Some(WRAPPER))));
        self
    }

    /// What the app knows of the text of a field of several lines: it hears of it when a key changes
    /// the field, and `takes` says which keys do.
    fn heard_by_the_app(&self, takes: fn(u16) -> bool) -> Arc<Mutex<String>> {
        let heard = Arc::new(Mutex::new(self.text()));
        let (text, app) = (self.text.clone(), heard.clone());
        *self.phone.generation.on_key.lock().unwrap() = Some(Box::new(move |usage| {
            let mut text = text.lock().unwrap();
            if !takes(usage) {
                return;
            }
            if usage == IosDeviceKeyMap::usage(InputKey::DeleteBackward) {
                text.pop();
            } else {
                text.push('x');
            }
            app.lock().unwrap().clone_from(&text);
        }));
        heard
    }

    /// The reading the Runtime finds the field in, before every action on it.
    async fn look(&self) {
        self.phone.connection.capture_perception(&PerceptionRequest::new(APP).unwrap()).await.unwrap();
    }

    async fn fill(&self, text: &str) -> TrailResult<()> {
        let action = PlatformElementInputAction::Fill {
            application_id: APP.to_owned(),
            target: field_target()?,
            text: text.to_owned(),
        };
        self.perform(action, self.grounding()?).await.map(|_| ())
    }

    async fn perform(
        &self,
        action: PlatformElementInputAction,
        grounding: GroundedElement,
    ) -> TrailResult<PlatformActionResult> {
        let request = PlatformInputActionRequest {
            action_id: "action".to_owned(),
            action: PlatformInputAction::Element(action),
            grounding: Some(Box::new(grounding)),
            scrolls_past_screen_reader: false,
            deadline: None,
        };
        self.phone.connection.perform_input(request).await
    }

    fn grounding(&self) -> TrailResult<GroundedElement> {
        Ok(GroundedElement {
            element_id: "node-1".to_owned(),
            signature: ElementSignature {
                role: self.role,
                platform_role: "AXTextField".to_owned(),
                accessibility_identifier: Some("name".to_owned()),
                label: None,
                value: None,
                frame_in_screen_points: ScreenRect::new(20.0, 300.0, 300.0, 40.0)?,
            },
            activation_point_in_screen_points: None,
            enabled: true,
            focused: None,
            placeholder: None,
            descendants: Vec::new(),
            ancestors: Vec::new(),
            keyboard_shown: None,
            accessibility_hint: None,
        })
    }

    fn text(&self) -> String {
        self.text.lock().unwrap().clone()
    }

    fn touches(&self) -> usize {
        self.phone.generation.touches.load(Ordering::SeqCst)
    }
}

#[tokio::test]
async fn a_fill_taps_the_field_that_has_no_keyboard_and_only_that_one() {
    for (focus, touches) in [(Focus::OnTouch, 1), (Focus::AlreadyThere, 0)] {
        let rig = Rig::new("Ada", focus);
        rig.fill("Grace").await.unwrap();
        assert_eq!((rig.text().as_str(), rig.touches()), ("Grace", touches));
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_tap_goes_where_the_element_takes_a_touch() {
    let rig = Rig::new("Ada", Focus::AlreadyThere);
    for (activation, x) in [(Some(ScreenPoint::new(310.0, 320.0).unwrap()), 310.0), (None, 170.0)] {
        let tap = PlatformElementInputAction::Tap { application_id: APP.to_owned(), target: field_target().unwrap() };
        let grounding = GroundedElement { activation_point_in_screen_points: activation, ..rig.grounding().unwrap() };
        let resolution = rig.perform(tap, grounding).await.unwrap().resolution.unwrap();
        let width = resolution.geometry.unwrap().viewport_in_screen_points.width;
        assert!((resolution.point.unwrap().x * width - x).abs() < 0.01);
    }
    assert_eq!(rig.touches(), 2);
    rig.phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_double_tap_counts_the_first_lifts_delivery_time_in_the_gap() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    use IosDeviceTouchPhase::{Down, Up};

    for (queue_ms, delivery_ms, second_down) in
        [(0, 0, 150), (0, 80, 150), (0, 100, 150), (0, 120, 170), (100, 0, 250), (120, 80, 270), (120, 110, 280)]
    {
        let clock = Arc::new(FakeRuntimeClock::new(0));
        let phone = FakePhone::with_clock(vec![FIELD], clock.clone());
        phone.ax.add(FIELD, text_field("name", 300.0));
        phone.ax.set_hit(Some(Arc::new(|_, _| Some(FIELD))));
        let rig = Rig { phone, role: PerceptionRole::TextField, text: Arc::default() };
        rig.look().await;
        let reports = Arc::new(Mutex::new(Vec::new()));
        *rig.phone.generation.on_touch.lock().unwrap() = Some(Box::new({
            let (reports, clock) = (reports.clone(), clock.clone());
            move |phase, point| {
                let mut reports = reports.lock().unwrap();
                let first_lift = reports.len() == 1;
                if first_lift {
                    clock.advance_by(queue_ms * 1_000_000);
                }
                reports.push((phase, clock.now() / 1_000_000, point));
                let elapsed = if first_lift { delivery_ms } else { 0 };
                clock.advance_by(elapsed * 1_000_000);
                Duration::from_millis(elapsed)
            }
        }));
        let action =
            PlatformElementInputAction::DoubleTap { application_id: APP.to_owned(), target: field_target().unwrap() };
        let perform = rig.perform(action, rig.grounding().unwrap());
        tokio::pin!(perform);
        loop {
            tokio::select! {
                result = &mut perform => {
                    result.unwrap();
                    break;
                }
                () = clock.wait_for_pending_sleeps(1) => clock.advance_by(10_000_000),
            }
        }
        let events = reports.lock().unwrap().clone();
        let point = events[0].2;
        assert_eq!(
            events,
            [(Down, 0, point), (Up, 50 + queue_ms, point), (Down, second_down, point), (Up, second_down + 50, point)],
            "first lift queued for {queue_ms} ms and returned {delivery_ms} ms after sending"
        );
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_text_the_app_does_not_expose_is_a_part_of_the_element_it_lies_in() {
    let inside = (130.0, 310.0, 80.0, 20.0);
    let beyond = (130.0, 100.0, 80.0, 400.0);
    let foreign = Some(FOREIGN_PROCESS);
    for (is_element, owner, frame, touches) in
        [(false, None, inside, 1), (true, None, inside, 0), (false, None, beyond, 0), (false, foreign, inside, 0)]
    {
        let rig = Rig::new("Ada", Focus::AlreadyThere);
        let text = FakeRemoteAxElement {
            label: "Tap once".to_owned(),
            frame: Some(frame),
            automation_type: IosAutomationElementType::StaticText.raw_value(),
            is_element,
            ..FakeRemoteAxElement::default()
        };
        rig.phone.ax.add(WRAPPER, text);
        rig.look().await;
        if let Some(pid) = owner {
            rig.phone.ax.set_owner(WRAPPER, pid);
        }
        rig.phone.ax.set_hit(Some(Arc::new(|_, _| Some(WRAPPER))));
        let tap = PlatformElementInputAction::Tap { application_id: APP.to_owned(), target: field_target().unwrap() };
        let tapped = rig.perform(tap, rig.grounding().unwrap()).await;
        let case = format!("element: {is_element}, owner: {owner:?}, {frame:?}");
        let refused = (touches == 0).then_some(TrailErrorCode::TargetNotActionable);
        assert_eq!(tapped.err().map(|error| error.code), refused, "{case}");
        assert_eq!(rig.touches(), touches, "{case}");
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_scroll_brakes_its_finger_and_a_persons_swipe_does_not() {
    let rig = Rig::new("Ada", Focus::AlreadyThere);
    let swipe = async |scrolls| {
        let action = PlatformInputAction::Physical(PhysicalInputAction::Swipe {
            from: NormalizedPoint::new(0.5, 0.8).unwrap(),
            to: NormalizedPoint::new(0.5, 0.2).unwrap(),
            duration: InputDuration::new(700).unwrap(),
        });
        let request = PlatformInputActionRequest {
            action_id: "action".to_owned(),
            action,
            grounding: None,
            scrolls_past_screen_reader: scrolls,
            deadline: None,
        };
        rig.phone.connection.perform_input(request).await.unwrap();
        let path = rig.phone.generation.path.lock().unwrap().clone();
        // The last report lifts the finger where it already is.
        path.windows(2).map(|pair| pair[0].y - pair[1].y).collect::<Vec<_>>()
    };
    let person = swipe(false).await;
    let scroll = swipe(true).await;
    let distance = |steps: &[u16]| steps.iter().map(|step| u32::from(*step)).sum::<u32>();
    assert_eq!(distance(&person), distance(&scroll));

    let (first, last) = (person[0], person[person.len() - 2]);
    assert!(first.abs_diff(last) <= 1, "{first} then {last}");
    let (first, last) = (scroll[0], scroll[scroll.len() - 2]);
    assert!(last * 20 < first, "{first} then {last}");
    rig.phone.connection.shutdown().await;
}

#[tokio::test]
async fn an_empty_field_that_answers_its_placeholder_is_cleared() {
    let rig = Rig::new("", Focus::AlreadyThere);
    rig.fill("").await.unwrap();
    assert_eq!(rig.text(), "");
    rig.phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_field_in_use_is_filled_when_the_whole_tree_does_not_arrive() {
    for focus in [Focus::AlreadyThere, Focus::Late] {
        let rig = Rig::new("Ada", focus).with_a_tree_cut_short();
        rig.look().await;
        rig.fill("Grace").await.unwrap();
        assert_eq!(rig.text(), "Grace");
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_field_of_several_lines_is_filled_and_its_app_hears_of_it() {
    for text in ["Grace\nHopper", ""] {
        let rig = Rig::new("Ada", Focus::OnTouch).with_several_lines();
        let heard = rig.heard_by_the_app(|_| true);
        rig.look().await;
        rig.fill(text).await.unwrap();
        assert_eq!((rig.text().as_str(), heard.lock().unwrap().as_str(), rig.touches()), (text, text, 1));
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_field_of_several_lines_whose_app_may_not_know_the_text_is_not_called_filled() {
    let only_erases: fn(u16) -> bool = |usage| usage == IosDeviceKeyMap::usage(InputKey::DeleteBackward);
    let never_erases: fn(u16) -> bool = |usage| usage != IosDeviceKeyMap::usage(InputKey::DeleteBackward);
    for (takes, left) in [(only_erases, "Grace"), (never_erases, "Gracex")] {
        let rig = Rig::new("Ada", Focus::OnTouch).with_several_lines();
        rig.heard_by_the_app(takes);
        rig.look().await;
        assert_eq!(rig.fill("Grace").await.unwrap_err().code, TrailErrorCode::ActionOutcomeUnknown);
        assert_eq!(rig.text(), left);
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_field_of_several_lines_is_not_filled_when_it_may_be_another() {
    let several_lines = || Rig::new("Ada", Focus::OnTouch).with_several_lines();
    let moved = several_lines();
    moved.look().await;
    moved.phone.ax.update(FIELD, |field| field.frame = Some((20.0, 420.0, 300.0, 40.0)));
    let shares_its_name = several_lines();
    shares_its_name.phone.ax.update(OTHER_FIELD, |other| other.identifier = "name".to_owned());
    shares_its_name.look().await;
    // The other field comes over it once its point was found clear.
    let covered = several_lines();
    covered.look().await;
    let asked = AtomicUsize::new(0);
    let answer = move |_, _| Some(if asked.fetch_add(1, Ordering::SeqCst) == 0 { WRAPPER } else { OTHER_FIELD });
    covered.phone.ax.set_hit(Some(Arc::new(answer)));
    for rig in [moved, shares_its_name, covered] {
        assert_eq!(refusal(&rig).await, ("point_on_another_element".to_owned(), "Ada".to_owned()));
        assert_eq!(rig.touches(), 0);
        rig.phone.connection.shutdown().await;
    }
}

#[tokio::test]
async fn a_field_the_screen_no_longer_shows_is_not_filled() {
    let rig = Rig::new("Ada", Focus::AlreadyThere);
    rig.look().await;
    // The old field still answers at its point, and another took its place.
    rig.phone.ax.update(OTHER_FIELD, |other| {
        other.identifier = "name".to_owned();
        other.traits_provider = Some(Arc::new(|| EDITING));
    });
    rig.phone.ax.update(ROOT, |root| root.children = vec![OTHER_FIELD]);
    assert_eq!(refusal(&rig).await, ("object_changed".to_owned(), "Ada".to_owned()));
    rig.phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_fill_that_never_gets_the_keyboard_changes_nothing_and_says_what_was_wrong() {
    let elsewhere = Rig::new("Ada", Focus::OnAnotherField);
    let cut = Rig::new("Ada", Focus::AlreadyThere).with_a_tree_cut_short();
    // Focused, with nothing that says the keyboard is its own.
    cut.phone.ax.update(FIELD, |field| {
        field.traits_provider = None;
        field.is_focused = true;
    });
    for (rig, cause) in [(elsewhere, "focus_on_another_element"), (cut, "tree_truncated")] {
        rig.look().await;
        assert_eq!(refusal(&rig).await, (cause.to_owned(), "Ada".to_owned()));
        rig.phone.connection.shutdown().await;
    }
}

/// The reason a fill is refused for, and the text the field keeps.
async fn refusal(rig: &Rig) -> (String, String) {
    let error = rig.fill("Grace").await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    let cause = error.details.iter().find(|detail| detail.key == "cause").map(|detail| detail.value.clone());
    (cause.unwrap_or_default(), rig.text())
}
