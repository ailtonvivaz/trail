//! Filling a field of a physical iPhone, over a scripted accessibility service.

use std::sync::atomic::Ordering;
use std::sync::{Arc, Mutex};

use trail_base::{TrailErrorCode, TrailResult};
use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_shared::IosAutomationElementType;
use trail_runtime::{
    DeviceSessionConnection as _, ElementSignature, ElementTarget, ElementTargetSelectors, GroundedElement,
    InputConnection as _, PerceptionRole, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
    ScreenRect,
};

use super::fake_phone::{APP, FakePhone, ROOT};

const PLACEHOLDER: &str = "Name";
/// `UIAccessibilityTraitIsEditing`.
const EDITING: u64 = 1 << 21;
const FIELD: u64 = 2;
const OTHER_FIELD: u64 = 3;

/// Which field takes the keyboard.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Focus {
    AlreadyThere,
    OnTouch,
    OnAnotherField,
}

/// An app with two fields, the first one holding `text`.
struct Rig {
    phone: FakePhone,
    text: Arc<Mutex<String>>,
}

fn text_field(identifier: &str, y: f64) -> FakeRemoteAxElement {
    FakeRemoteAxElement {
        identifier: identifier.to_owned(),
        frame: Some((20.0, y, 300.0, 40.0)),
        automation_type: IosAutomationElementType::TextField.raw_value(),
        ..FakeRemoteAxElement::default()
    }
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
        Self { phone, text }
    }

    async fn fill(&self, text: &str) -> TrailResult<()> {
        let target = ElementTarget::new(ElementTargetSelectors {
            accessibility_identifier: Some("name".to_owned()),
            ..ElementTargetSelectors::default()
        })?;
        let grounding = GroundedElement {
            element_id: "node-1".to_owned(),
            signature: ElementSignature {
                role: PerceptionRole::TextField,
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
        };
        let action = PlatformElementInputAction::Fill { application_id: APP.to_owned(), target, text: text.to_owned() };
        let request = PlatformInputActionRequest {
            action_id: "fill".to_owned(),
            action: PlatformInputAction::Element(action),
            grounding: Some(Box::new(grounding)),
            scrolls_past_screen_reader: false,
        };
        self.phone.connection.perform_input(request).await.map(|_| ())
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
async fn an_empty_field_that_answers_its_placeholder_is_cleared() {
    let rig = Rig::new("", Focus::AlreadyThere);
    rig.fill("").await.unwrap();
    assert_eq!(rig.text(), "");
    rig.phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_fill_that_never_gets_the_keyboard_changes_nothing_and_says_what_was_wrong() {
    let elsewhere = Rig::new("Ada", Focus::OnAnotherField);
    let cut = Rig::new("Ada", Focus::AlreadyThere);
    // Deeper than a reading goes: every one is cut.
    for id in 100..170 {
        cut.phone.ax.add(id, FakeRemoteAxElement { children: vec![id + 1], ..FakeRemoteAxElement::default() });
    }
    cut.phone.ax.update(ROOT, |root| root.children.push(100));
    for (rig, cause) in [(elsewhere, "focus_on_another_element"), (cut, "tree_truncated")] {
        let error = rig.fill("Grace").await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
        let named = error.details.iter().find(|detail| detail.key == "cause").map(|detail| detail.value.as_str());
        assert_eq!((named, rig.text().as_str()), (Some(cause), "Ada"));
        rig.phone.connection.shutdown().await;
    }
}
