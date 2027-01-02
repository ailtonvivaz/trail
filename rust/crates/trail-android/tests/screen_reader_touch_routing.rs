//! With TalkBack exploring by touch a touch goes to the device as a person's finger; with it off,
//! and for typing and keys, the Runner path stays.

use std::cell::Cell;
use std::collections::HashSet;

use trail_android::screen_reader_touch_routing::{Plan, plan, touch_point};
use trail_base::TrailResult;
use trail_runtime::{
    ElementSignature, ElementTarget, ElementTargetSelectors, GroundedElement, InputDuration, InputKey, NormalizedPoint,
    PerceptionRole, PhysicalInputAction, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
    ScreenPoint, ScreenRect,
};

fn viewport() -> ScreenRect {
    ScreenRect::new(0.0, 0.0, 400.0, 800.0).unwrap()
}

fn point(x: f64, y: f64) -> NormalizedPoint {
    NormalizedPoint::new(x, y).unwrap()
}

fn duration(milliseconds: u64) -> InputDuration {
    InputDuration::new(milliseconds).unwrap()
}

fn target(label: &str) -> ElementTarget {
    ElementTarget::new(ElementTargetSelectors { label: Some(label.to_owned()), ..Default::default() }).unwrap()
}

fn request(action: PlatformInputAction) -> PlatformInputActionRequest {
    PlatformInputActionRequest {
        action_id: "action-1".to_owned(),
        action,
        grounding: None,
        scrolls_past_screen_reader: false,
        deadline: None,
    }
}

fn grounding(frame: ScreenRect, activation: Option<ScreenPoint>) -> GroundedElement {
    GroundedElement {
        element_id: "node-1".to_owned(),
        signature: ElementSignature {
            role: PerceptionRole::Button,
            platform_role: "android.widget.Button".to_owned(),
            accessibility_identifier: None,
            label: Some("Save".to_owned()),
            value: None,
            frame_in_screen_points: frame,
        },
        activation_point_in_screen_points: activation,
        enabled: true,
        focused: None,
        placeholder: None,
        descendants: Vec::new(),
        ancestors: Vec::new(),
        keyboard_shown: None,
        accessibility_hint: None,
    }
}

async fn planned(request: &PlatformInputActionRequest, explores_touch: bool) -> TrailResult<Option<Plan>> {
    plan(request, async move || explores_touch, async || Ok(viewport())).await
}

fn element_tap(target: ElementTarget) -> PlatformInputAction {
    PlatformInputAction::Element(PlatformElementInputAction::Tap { application_id: "app".to_owned(), target })
}

#[tokio::test]
async fn with_the_reader_off_every_action_keeps_its_usual_path() {
    let middle = point(0.5, 0.5);
    let application_id = || "app".to_owned();
    let actions = [
        PlatformInputAction::Physical(PhysicalInputAction::Tap { point: middle }),
        PlatformInputAction::Physical(PhysicalInputAction::DoubleTap { point: middle }),
        PlatformInputAction::Physical(PhysicalInputAction::LongPress { point: middle, duration: duration(500) }),
        element_tap(target("Ok")),
        PlatformInputAction::Element(PlatformElementInputAction::DoubleTap {
            application_id: application_id(),
            target: target("Ok"),
        }),
        PlatformInputAction::Element(PlatformElementInputAction::Type {
            application_id: application_id(),
            target: target("Ok"),
            text: "a".to_owned(),
        }),
    ];

    for action in actions {
        let request = request(action);
        assert_eq!(planned(&request, false).await.unwrap(), None, "{:?}", request.action);
    }
}

#[tokio::test]
async fn with_the_reader_on_physical_touches_go_to_the_device_unchanged() {
    let from = point(0.25, 0.5);
    let held = duration(600);
    let touches = [
        PhysicalInputAction::Tap { point: from },
        PhysicalInputAction::DoubleTap { point: from },
        PhysicalInputAction::LongPress { point: from, duration: held },
        PhysicalInputAction::Swipe { from, to: point(0.25, 0.1), duration: held },
        PhysicalInputAction::Drag { from, to: point(0.5, 0.5), hold_duration: held, move_duration: held },
    ];

    for touch in touches {
        let request = request(PlatformInputAction::Physical(touch.clone()));
        let plan = planned(&request, true).await.unwrap().unwrap();
        assert_eq!(plan.request.action, PlatformInputAction::Physical(touch));
        assert_eq!(plan.request.action_id, "action-1");
    }
}

#[tokio::test]
async fn a_scroll_swipe_goes_past_the_reader_with_two_fingers() {
    let swipe = PhysicalInputAction::Swipe { from: point(0.5, 0.7), to: point(0.5, 0.3), duration: duration(300) };
    let gesture = request(PlatformInputAction::Physical(swipe.clone()));
    let mut scrolling = gesture.clone();
    scrolling.scrolls_past_screen_reader = true;

    let scroll = planned(&scrolling, true).await.unwrap().unwrap();
    assert!(scroll.two_fingers);
    assert_eq!(scroll.request.action, PlatformInputAction::Physical(swipe));
    assert!(!planned(&gesture, true).await.unwrap().unwrap().two_fingers);
    assert_eq!(planned(&scrolling, false).await.unwrap(), None);
}

#[tokio::test]
async fn with_the_reader_on_typing_keys_and_system_actions_never_read_the_state() {
    let actions = [
        PlatformInputAction::Physical(PhysicalInputAction::TypeFocused { text: "abc".to_owned() }),
        PlatformInputAction::Physical(PhysicalInputAction::PressKey {
            key: InputKey::Return,
            modifiers: HashSet::new(),
        }),
        PlatformInputAction::Physical(PhysicalInputAction::Home),
        PlatformInputAction::Physical(PhysicalInputAction::Back { best_effort: false }),
        PlatformInputAction::Element(PlatformElementInputAction::Type {
            application_id: "app".to_owned(),
            target: target("Name"),
            text: "abc".to_owned(),
        }),
        PlatformInputAction::Element(PlatformElementInputAction::Fill {
            application_id: "app".to_owned(),
            target: target("Name"),
            text: "abc".to_owned(),
        }),
    ];

    for action in actions {
        let request = request(action);
        let reads = Cell::new(0);
        let explores_touch = async || {
            reads.set(reads.get() + 1);
            true
        };
        let plan = plan(&request, explores_touch, async || Ok(viewport())).await.unwrap();
        assert_eq!(plan, None, "{:?}", request.action);
        assert_eq!(reads.get(), 0, "{:?}", request.action);
    }
}

#[tokio::test]
async fn element_touches_land_on_the_activation_point() {
    let frame = ScreenRect::new(0.0, 100.0, 400.0, 60.0).unwrap();
    let grounded = grounding(frame, Some(ScreenPoint::new(360.0, 130.0).unwrap()));
    let expected = point(0.9, 130.0 / 800.0);
    let held = duration(800);
    let application_id = || "app".to_owned();
    let cases = [
        (element_tap(target("Save")), PhysicalInputAction::Tap { point: expected }),
        (
            PlatformInputAction::Element(PlatformElementInputAction::DoubleTap {
                application_id: application_id(),
                target: target("Save"),
            }),
            PhysicalInputAction::DoubleTap { point: expected },
        ),
        (
            PlatformInputAction::Element(PlatformElementInputAction::LongPress {
                application_id: application_id(),
                target: target("Save"),
                duration: held,
            }),
            PhysicalInputAction::LongPress { point: expected, duration: held },
        ),
    ];

    for (action, touch) in cases {
        let mut request = request(action);
        request.grounding = Some(Box::new(grounded.clone()));
        let plan = planned(&request, true).await.unwrap().unwrap();
        assert_eq!(plan.request.action, PlatformInputAction::Physical(touch));
    }
}

#[test]
fn without_an_activation_point_the_frames_centre_is_used_and_clamped() {
    let centred = grounding(ScreenRect::new(100.0, 200.0, 200.0, 100.0).unwrap(), None);
    assert_eq!(touch_point(Some(&centred), viewport()).unwrap(), point(0.5, 250.0 / 800.0));

    let outside =
        grounding(ScreenRect::new(0.0, 0.0, 10.0, 10.0).unwrap(), Some(ScreenPoint::new(500.0, 900.0).unwrap()));
    assert_eq!(touch_point(Some(&outside), viewport()).unwrap(), point(1.0, 1.0));
}

#[tokio::test]
async fn an_element_touch_without_the_resolved_element_fails_instead_of_guessing() {
    assert!(planned(&request(element_tap(target("x"))), true).await.is_err());
}
