//! The one element resolver: what a query names in the snapshot is what input acts on.

use crate::support;

use support::*;
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};
use trail_runtime::*;

use PerceptionRole::{Button, Key, Keyboard, Other, Slider, Tab, Text, TextField};

#[derive(Clone)]
struct Node {
    role: PerceptionRole,
    parent: usize,
    identifier: Option<&'static str>,
    label: Option<&'static str>,
    value: Option<&'static str>,
    frame: (f64, f64, f64, f64),
    enabled: bool,
    hint: Option<ElementAccessibilityHint>,
}

fn n(role: PerceptionRole, frame: (f64, f64, f64, f64)) -> Node {
    Node { role, parent: 0, identifier: None, label: None, value: None, frame, enabled: true, hint: None }
}

/// A button across the screen.
fn button() -> Node {
    n(Button, (0.0, 100.0, 400.0, 40.0))
}

impl Node {
    fn parent(mut self, parent: usize) -> Self {
        self.parent = parent;
        self
    }
    fn id(mut self, identifier: &'static str) -> Self {
        self.identifier = Some(identifier);
        self
    }
    fn label(mut self, label: &'static str) -> Self {
        self.label = Some(label);
        self
    }
    fn value(mut self, value: &'static str) -> Self {
        self.value = Some(value);
        self
    }
}

fn screen(nodes: &[Node], system_owner: Option<&str>) -> PerceptionSnapshot {
    // A system surface over the app is reported as its `window`.
    let role = match system_owner {
        None => PerceptionRole::Application,
        Some(_) => PerceptionRole::Window,
    };
    let mut root = node(0, None, role, "AXApplication", rect(0.0, 0.0, 400.0, 800.0));
    root.system_owner = system_owner.map(str::to_owned);
    let mut platform = vec![root];
    for (offset, seed) in nodes.iter().enumerate() {
        let frame = rect(seed.frame.0, seed.frame.1, seed.frame.2, seed.frame.3);
        let platform_role = if seed.role == Button { "AXButton" } else { "AXStaticText" };
        let mut built = node(offset + 1, Some(seed.parent), seed.role, platform_role, frame);
        built.accessibility_identifier = seed.identifier.map(str::to_owned);
        built.label = seed.label.map(str::to_owned);
        built.value = seed.value.map(str::to_owned);
        built.enabled = seed.enabled;
        built.activation_point_in_screen_points =
            Some(ScreenPoint::new(frame.x + frame.width / 2.0, frame.y + frame.height / 2.0).unwrap());
        built.accessibility_hint = seed.hint.clone();
        platform.push(built);
    }
    build("app.trail.fixture", geometry(400.0, 800.0, 3.0), platform)
}

fn snapshot(nodes: &[Node]) -> PerceptionSnapshot {
    screen(nodes, None)
}

fn query(fields: ElementQueryFields) -> ElementQuery {
    ElementQuery::new(fields).unwrap()
}

fn by_id(identifier: &str) -> ElementQuery {
    query(ElementQueryFields { accessibility_identifier: Some(identifier.into()), ..ElementQueryFields::default() })
}

fn by_value(value: &str) -> ElementQuery {
    query(ElementQueryFields { value: Some(value.into()), ..ElementQueryFields::default() })
}

fn by_label(label: &str) -> ElementQuery {
    query(ElementQueryFields { label: Some(label.into()), ..ElementQueryFields::default() })
}

fn resolve(query: &ElementQuery, snapshot: &PerceptionSnapshot) -> Result<ResolvedElementQuery, TrailError> {
    ElementQueryResolver::resolve(query, snapshot)
}

fn resolved(query: &ElementQuery, snapshot: &PerceptionSnapshot) -> ResolvedElementQuery {
    resolve(query, snapshot).unwrap()
}

fn refused(query: &ElementQuery, snapshot: &PerceptionSnapshot) -> TrailError {
    resolve(query, snapshot).unwrap_err()
}

/// `hasText` is satisfied by the element the query names.
fn assert_shows(query: &ElementQuery, text: &str, snapshot: &PerceptionSnapshot) {
    let condition = ElementWaitCondition::new(query.clone(), ElementWaitUntil::HasText, Some(text.to_owned())).unwrap();
    let verdict = ElementWaitEvaluator::evaluate(&ElementSighting::perception(query, snapshot), &condition, None);
    assert_eq!((verdict.state, verdict.satisfied), (ElementWaitState::Present, true));
}

fn reason(error: &TrailError) -> Option<&str> {
    error.detail_value("reason")
}

fn covered_by(error: &TrailError, cause: &str) {
    assert_eq!(reason(error), Some("target_covered"));
    assert_eq!(error.detail_value("cause"), Some(cause));
}

fn has_detail(error: &TrailError, key: &str) -> bool {
    error.details.iter().any(|d: &TrailErrorDetail| d.key == key)
}

#[test]
fn grounding_says_whether_its_snapshot_shows_the_keyboard() {
    let field = n(TextField, (0.0, 100.0, 400.0, 40.0)).id("field");
    let without = snapshot(std::slice::from_ref(&field));
    let with = snapshot(&[field, n(Key, (0.0, 600.0, 40.0, 40.0)).label("q")]);
    assert_eq!(ElementQueryResolver::keyboard_shown(&without), Some(false));
    assert_eq!(ElementQueryResolver::keyboard_shown(&with), Some(true));
    assert_eq!(resolved(&by_id("field"), &with).grounding.keyboard_shown, Some(true));
}

#[test]
fn index_is_the_nth_match_in_document_order() {
    let s = snapshot(&[
        n(Text, (0.0, 50.0, 400.0, 40.0)).id("permissions.list").label("System permissions"),
        button().id("permissions.list").label("Camera"),
        n(Button, (0.0, 140.0, 400.0, 40.0)).id("permissions.list").label("Photos"),
    ]);
    let second = resolved(
        &query(ElementQueryFields {
            accessibility_identifier: Some("permissions.list".into()),
            index: Some(2),
            ..ElementQueryFields::default()
        }),
        &s,
    );
    assert_eq!(second.element.label.as_deref(), Some("Photos"));
    assert!(second.grounding.activation_point_in_screen_points.is_some());
}

#[test]
fn a_repeated_identifier_is_narrowed_by_label_or_value() {
    let s = snapshot(&[
        button().id("permissions.list").label("Camera, not_determined"),
        n(Button, (0.0, 140.0, 400.0, 40.0)).id("permissions.list").label("Photos, not_determined"),
    ]);
    for (label, value, expected) in [
        (Some("Photos, not_determined"), None, "Photos, not_determined"),
        (None, Some("Camera, not_determined"), "Camera, not_determined"),
    ] {
        let q = query(ElementQueryFields {
            label: label.map(str::to_owned),
            value: value.map(str::to_owned),
            accessibility_identifier: Some("permissions.list".into()),
            ..ElementQueryFields::default()
        });
        assert_eq!(resolved(&q, &s).element.label.as_deref(), Some(expected));
    }
}

#[test]
fn label_matches_the_accessibility_label_only() {
    let s = snapshot(&[
        n(TextField, (0.0, 100.0, 400.0, 40.0)).label("Name").value("Close"),
        n(Button, (0.0, 200.0, 400.0, 40.0)).label("Close"),
    ]);
    assert_eq!(resolved(&by_label("Close"), &s).element.role, Button);
}

#[test]
fn a_tie_prefers_the_element_on_screen_then_the_one_that_acts() {
    let s = snapshot(&[
        n(Button, (0.0, 900.0, 400.0, 40.0)).label("Continue"),
        n(Text, (0.0, 100.0, 400.0, 40.0)).label("Continue"),
        n(Button, (0.0, 300.0, 400.0, 40.0)).label("Continue"),
    ]);
    let found = resolved(&by_value("Continue"), &s);
    assert_eq!(found.element.frame_in_screen_points.y, 300.0);

    let tie = snapshot(&[button().label("Delete"), n(Button, (0.0, 300.0, 400.0, 40.0)).label("Delete")]);
    assert_eq!(refused(&by_value("Delete"), &tie).code, TrailErrorCode::TargetAmbiguous);

    // Duplicate controls inside a collapsed zero-height accordion do not make the single visible
    // control ambiguous.
    let fare = |parent, y| n(Button, (20.0, y, 360.0, 48.0)).parent(parent).id("btn_select_fare").label("Selecionar");
    let accordions = snapshot(&[
        n(Other, (0.0, 100.0, 400.0, 120.0)).id("accordion.expanded"),
        fare(1, 140.0),
        n(Other, (0.0, 240.0, 400.0, 0.0)).id("accordion.collapsed"),
        fare(3, 240.0),
    ]);
    let found = resolved(&by_id("btn_select_fare"), &accordions);
    assert_eq!(found.element.element_id, "node-2");

    // When one duplicate is covered and only one is clear, the clear one is selected.
    let covered =
        snapshot(&[fare(0, 100.0), n(Button, (0.0, 90.0, 400.0, 70.0)).id("overlay").label("Banner"), fare(0, 300.0)]);
    let found = resolved(&by_id("btn_select_fare"), &covered);
    assert_eq!(found.element.element_id, "node-3");
}

#[test]
fn a_target_that_is_not_hittable_names_why() {
    let refusal = |mut seed: Node, enabled| {
        seed.enabled = enabled;
        refused(&by_id("t"), &snapshot(&[seed.id("t").label("T")]))
    };
    let disabled = refusal(button(), false);
    assert_eq!(reason(&disabled), Some(tap_refusal_reason::NOT_HITTABLE));
    assert_eq!(disabled.detail_value("cause"), Some("disabled"));
    let far = refusal(n(Button, (0.0, 1200.0, 400.0, 40.0)), true);
    assert_eq!(reason(&far), Some("target_not_hittable"));
    assert_eq!(far.detail_value("cause"), Some("offscreen"));
    let flat = refusal(n(Button, (10.0, 100.0, 0.0, 0.0)), true);
    assert_eq!(reason(&flat), Some("target_not_hittable"));
    assert_eq!(flat.detail_value("cause"), Some("zero_size"));
}

#[test]
fn a_seal_that_takes_no_touch_drawn_later_does_not_cover() {
    let entry = || n(Button, (0.0, 150.0, 400.0, 44.0)).id("entry").label("Multi-touch");
    let seal = |role| n(role, (300.0, 60.0, 90.0, 30.0)).id("app-shell.runtime").label("Runtime");
    let s = snapshot(&[entry(), seal(Text)]);
    let found = resolved(&by_value("Multi-touch"), &s);
    assert_eq!(found.element.accessibility_identifier.as_deref(), Some("entry"));
    // Even a seal that acts but lies elsewhere leaves the entry free.
    let s = snapshot(&[entry(), seal(Button)]);
    let found = resolved(&by_value("Multi-touch"), &s);
    assert_eq!(found.element.label.as_deref(), Some("Multi-touch"));
}

#[test]
fn a_disabled_element_is_refused_never_tapped() {
    let mut seed = button().id("biometrics.authenticate").label("Authenticate");
    seed.enabled = false;
    let error = refused(&by_id("biometrics.authenticate"), &snapshot(&[seed]));
    assert_eq!(error.code, TrailErrorCode::TargetNotActionable);
    assert_eq!(reason(&error), Some("target_not_hittable"));
}

#[test]
fn an_element_whose_center_is_off_screen_is_refused_with_where_it_is() {
    let far = n(Button, (0.0, 1200.0, 400.0, 40.0)).id("far").label("Far");
    let error = refused(&by_id("far"), &snapshot(&[far]));
    assert_eq!(reason(&error), Some("target_not_hittable"));
    assert!(has_detail(&error, "y"));
}

fn signature(
    role: PerceptionRole,
    platform_role: &str,
    identifier: Option<&str>,
    label: Option<&str>,
    frame: ScreenRect,
) -> ElementSignature {
    ElementSignature {
        role,
        platform_role: platform_role.to_owned(),
        accessibility_identifier: identifier.map(str::to_owned),
        label: label.map(str::to_owned),
        value: None,
        frame_in_screen_points: frame,
    }
}

#[test]
fn a_later_element_that_acts_and_holds_the_activation_point_covers_the_target() {
    let s = snapshot(&[
        n(Button, (250.0, 290.0, 110.0, 64.0)).id("cell").label("Cell"),
        n(Button, (254.0, 288.0, 132.0, 72.0)).id("overlay").label("Topmost overlay"),
    ]);
    covered_by(&refused(&by_id("cell"), &s), "Topmost overlay");
    // The element's own content is not a cover.
    let own = snapshot(&[button().id("row").label("Row"), button().parent(1).id("row.inner").label("Inner")]);
    resolved(&by_id("row"), &own);

    // A hit-test that lands on the element's own accessible parent wrapper is not covered; an
    // unrelated sibling occupying the same point still covers it.
    let inner = resolved(&by_id("row.inner"), &own);
    let point = ScreenPoint::new(200.0, 120.0).unwrap();
    let parent_hit = ElementSignature::from(&own.elements[1]);
    assert_eq!(TapHitTest::judge(&inner.grounding, &parent_hit, "Row", point, None), TapHitVerdict::Clear);
    let sibling = signature(Button, "AXButton", Some("other.overlay"), Some("Overlay"), rect(0.0, 100.0, 400.0, 40.0));
    assert_eq!(
        TapHitTest::judge(&inner.grounding, &sibling, "Overlay", point, None),
        TapHitVerdict::Covered { cause: "Overlay".to_owned() }
    );
}

#[test]
fn a_screen_drawn_over_the_app_is_told_by_its_size_from_what_lets_the_touch_through() {
    let s = snapshot(&[
        n(Other, (0.0, 0.0, 400.0, 800.0)).id("home.screen"),
        n(Tab, (193.0, 740.0, 100.0, 54.0)).parent(1).id("tab.fixtures").label("Fixtures"),
        n(Other, (0.0, 0.0, 400.0, 800.0)).id("canvas"),
    ]);
    let viewport = rect(0.0, 0.0, 400.0, 800.0);
    let tab = resolved(&by_id("tab.fixtures"), &s).grounding;
    let under = |target: &GroundedElement, recipient: &ElementSignature| {
        TapHitTest::is_under_screen(target, recipient, TapHitTest::touch_point(target).unwrap(), &viewport)
    };
    let unnamed = |frame| signature(Other, "AXGroup", None, None, frame);

    // A launch screen, and a panel of the size of the screen on its way out.
    assert!(under(&tab, &unnamed(viewport)));
    assert!(under(&tab, &unnamed(rect(0.0, 300.0, 400.0, 800.0))));
    // A transition panel of React Native with a label and an id, still not an accessibility element.
    assert!(under(&tab, &signature(Other, "AXGroup", Some("panel"), Some("Leg 1, From A to B"), viewport)));
    // The panel once it passed the element; a sheet; the content of a long list, at its top and scrolled.
    assert!(!under(&tab, &unnamed(rect(0.0, -300.0, 400.0, 800.0))));
    assert!(!under(&tab, &unnamed(rect(8.0, 415.0, 384.0, 385.0))));
    assert!(!under(&tab, &unnamed(rect(0.0, 116.0, 400.0, 2_583.0))));
    assert!(!under(&tab, &unnamed(rect(0.0, -500.0, 400.0, 2_583.0))));
    // The element itself, the text it draws, and the screen it is in, known by its name.
    assert!(!under(&tab, &ElementSignature::from(&s.elements[2])));
    assert!(!under(&tab, &signature(Text, "AXStaticText", None, Some("Fixtures"), rect(210.0, 760.0, 60.0, 16.0))));
    assert!(!under(&tab, &ElementSignature::from(&s.elements[1])));
    // What the routing of iOS 27.3 answers for a free button drawn by SwiftUI over a full-screen map,
    // and photo, and the application, which holds every element.
    for (role, platform_role, identifier, label) in [
        (PerceptionRole::Image, "AXImage", None, None),
        (PerceptionRole::Image, "AXImage", Some("photo"), Some("Photo")),
        (PerceptionRole::Application, "AXApplication", None, None),
    ] {
        assert!(!under(&tab, &signature(role, platform_role, identifier, label, viewport)), "{platform_role}");
    }
    // A target as large as the screen cannot be told from a cover.
    let canvas = resolved(&by_id("canvas"), &s).grounding;
    assert!(!under(&canvas, &unnamed(viewport)));
}

#[test]
fn ancestors_and_descendants_never_cover_the_seat() {
    // A large grid: the row is a slider, the cell a child group, its drawing a subtree laid over
    // the seat. Siblings share the slider.
    let group = |parent, frame| n(Other, frame).parent(parent);
    let seat = |parent, id, x| n(Button, (x, 438.0, 32.0, 32.0)).parent(parent).id(id);
    let s = snapshot(&[
        n(Other, (0.0, 0.0, 400.0, 800.0)).id("content"),
        n(Slider, (16.0, 430.0, 379.0, 48.0)).parent(1).id("seat-row-6"),
        seat(2, "seat-6A", 29.0),
        group(3, (29.0, 438.0, 32.0, 32.0)),
        group(4, (29.0, 438.0, 32.0, 32.0)),
        group(5, (31.0, 440.0, 28.0, 28.0)),
        group(5, (33.0, 442.0, 24.0, 24.0)),
        seat(2, "seat-6B", 70.0),
    ]);
    let q = by_id("seat-6A");
    let found = resolved(&q, &s);
    assert_eq!(found.element.accessibility_identifier.as_deref(), Some("seat-6A"));
    // The element wait and scroll-into-view read the very same rule.
    assert_eq!(ElementSighting::perception(&q, &s).tree_covered_by, None);
}

// A trimmed tree and hit probes from a sample app on a physical iPhone.
const NETWORK_HINT: &str = "fetch GET/POST/PUT/DELETE, errors, redirects, slow, images and failures.";

fn network() -> Node {
    let mut seed = n(Button, (16.0, 686.999_997_456_868_5, 370.0, 72.0)).id("network.entry").label("Network");
    seed.hint = Some(ElementAccessibilityHint { text: NETWORK_HINT.to_owned(), process_id: 4242 });
    seed
}

fn network_subtitle() -> Node {
    n(Text, (76.0, 717.666_664_441_426_6, 265.666_656_494_140_6, 29.666_666_030_883_79)).label(NETWORK_HINT)
}

#[test]
fn a_folded_subtitle_matches_only_its_own_button_and_process() {
    for independent_text in [false, true] {
        let crash = n(Button, (16.0, 614.999_997_456_868_5, 370.0, 72.0)).id("crash.entry").label("Crash");
        let mut seeds = vec![crash, network()];
        if independent_text {
            seeds.push(network_subtitle());
        }
        let grounding = resolved(&by_id("network.entry"), &snapshot(&seeds)).grounding;
        let f = network_subtitle().frame;
        let hit = signature(Text, "automation:48/role:17", None, Some(NETWORK_HINT), rect(f.0, f.1, f.2, f.3));
        assert_eq!(grounding.is_hit(&hit, Some(4242)), !independent_text);
        assert!(!grounding.is_hit(&hit, Some(123)));
    }
}

#[test]
fn reported_parts_belong_to_the_button_and_a_separate_surface_can_cover_it() {
    // The observed hit nodes attached as descendants, to exercise the subtree path.
    let s = snapshot(&[
        network(),
        n(Text, (76.0, 698.666_664_441_426_6, 265.666_656_494_140_6, 16.0)).parent(1).label("Network"),
        network_subtitle().parent(1),
        n(Text, (37.333_333_492_279_05, 712.999_997_456_868_5, 19.333_333_969_116_21, 19.666_666_030_883_79))
            .parent(1)
            .label("\u{F350}"),
        n(Other, (32.0, 708.0, 18.0, 18.0)).parent(1),
    ]);
    let grounding = resolved(&by_id("network.entry"), &s).grounding;
    for child in &s.elements[2..] {
        assert!(grounding.is_hit(&ElementSignature::from(child), None));
    }
    let frame = grounding.signature.frame_in_screen_points;
    for other in [
        signature(PerceptionRole::Window, "AXWindow", None, None, frame),
        signature(Button, "AXButton", Some("sheet.close"), Some("Close"), frame),
        signature(Key, "AXKey", None, Some("space"), frame),
    ] {
        assert!(!grounding.is_hit(&other, None));
    }
}

#[test]
fn a_button_in_the_gap_between_tabs_is_covered_by_the_tab_bar() {
    let tab = |label, x, y, width, height| n(Tab, (x, y, width, height)).parent(3).label(label);
    let s = snapshot(&[
        // Content first in pre-order, so every tab after it could cover it.
        n(Button, (16.0, 300.0, 368.0, 56.0)).id("btn_origin").label("Origem"),
        n(Button, (24.0, 700.0, 352.0, 64.0)).id("btn_search").label("Buscar"),
        n(Other, (0.0, 0.0, 400.0, 800.0)),
        // Segmented tabs at the top, same parent (a flat tree): their own bar, not one box
        // reaching down to the tab bar.
        tab("Ida e volta", 16.0, 80.0, 120.0, 36.0),
        tab("Um trecho", 264.0, 80.0, 120.0, 36.0),
        tab("Início", 30.0, 700.0, 44.0, 52.0),
        tab("Buscar", 90.0, 700.0, 90.0, 52.0),
        tab("Log-in", 220.0, 700.0, 70.0, 52.0),
    ]);
    resolved(&by_id("btn_origin"), &s);
    covered_by(&refused(&by_id("btn_search"), &s), "tab bar");
    assert_eq!(resolved(&by_value("Início"), &s).element.role, Tab);
}

#[test]
fn a_bar_item_reported_as_a_button_is_part_of_the_bar() {
    // A flat tree, every item a child of the application; two items report as buttons.
    let item = |role, id, x, y, width, height| n(role, (x, y, width, height)).id(id);
    let s = snapshot(&[
        item(Button, "btn_add_trip", 330.0, 690.0, 48.0, 60.0),
        item(Button, "main-tabs.item.home", 32.0, 684.0, 44.0, 52.0),
        item(Tab, "main-tabs.item.search", 80.3, 684.0, 44.0, 52.0),
        item(Button, "main-tabs.item.orders", 132.7, 684.0, 44.0, 52.0),
        item(Tab, "main-tabs.item.my-trips", 185.0, 684.0, 136.7, 52.0),
        item(Tab, "main-tabs.item.rewards", 326.0, 684.0, 44.0, 52.0),
    ]);
    for id in ["main-tabs.item.home", "main-tabs.item.orders", "main-tabs.item.search"] {
        let found = resolved(&by_id(id), &s);
        assert_eq!(found.element.accessibility_identifier.as_deref(), Some(id));
    }
    // Content under the bar (taller than its row, crossing a tab) stays covered by it.
    covered_by(&refused(&by_id("btn_add_trip"), &s), "tab bar");
}

#[test]
fn a_private_use_glyph_does_not_stop_the_visible_text_from_matching() {
    let s = snapshot(&[n(Button, (16.0, 300.0, 368.0, 56.0)).label("Pay in installments, \u{F1A9}")]);
    let found = resolved(&by_value("Pay in installments,"), &s);
    assert_eq!(found.element.label.as_deref(), Some("Pay in installments, \u{F1A9}"));
}

#[test]
fn a_field_under_the_keyboard_names_the_keyboard() {
    let s = snapshot(&[
        n(TextField, (16.0, 600.0, 368.0, 44.0)).id("inpt_number"),
        n(Keyboard, (0.0, 520.0, 400.0, 280.0)),
        // A suggestion inside the keyboard sits right on the field's point.
        n(Button, (0.0, 600.0, 200.0, 44.0)).parent(2).label("t"),
    ]);
    let error = refused(&by_id("inpt_number"), &s);
    covered_by(&error, "keyboard");
    assert!(error.message.starts_with("The keyboard is drawn over"));
}

#[test]
fn a_group_inside_the_keyboard_past_the_screen_does_not_cover_the_app() {
    let s = snapshot(&[
        n(TextField, (16.0, 160.0, 368.0, 44.0)).id("input-field"),
        n(Keyboard, (0.0, 546.0, 402.0, 328.0)),
        n(Other, (0.0, -54.0, 402.0, 1244.0)).parent(2),
        n(Other, (0.0, 546.0, 402.0, 44.0)).parent(3),
        n(Key, (4.0, 600.0, 36.0, 46.0)).parent(2).label("q"),
    ]);
    let field = resolved(&by_id("input-field"), &s);
    assert_eq!(field.element.accessibility_identifier.as_deref(), Some("input-field"));
}

#[test]
fn loose_keys_cover_as_the_keyboard() {
    let key = |label, x, y, width| n(Key, (x, y, width, 46.0)).label(label);
    let s = snapshot(&[
        n(TextField, (16.0, 610.0, 368.0, 44.0)).id("inpt_number"),
        key("q", 4.0, 560.0, 36.0),
        // A gap between keys lies on the field's point: the keyboard still covers it.
        key("t", 164.0, 660.0, 36.0),
        key("space", 100.0, 740.0, 200.0),
    ]);
    let error = refused(&by_id("inpt_number"), &s);
    covered_by(&error, "keyboard");
    assert!(error.message.starts_with("The keyboard is drawn over"));
    // A key is never covered by its sibling keys.
    assert_eq!(resolved(&by_value("t"), &s).element.role, Key);
}

#[test]
fn with_the_keyboard_up_a_missing_element_says_the_keyboard_may_hide_it() {
    let field = || n(TextField, (24.0, 320.0, 352.0, 61.0)).id("inpt_fullname");
    let with_keyboard =
        snapshot(&[field(), n(Key, (4.0, 590.0, 39.0, 54.0)).label("q"), n(Key, (44.0, 590.0, 39.0, 54.0)).label("w")]);
    let error = refused(&by_id("inpt_email"), &with_keyboard);
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert!(error.message.contains("The keyboard is up"));
    assert_eq!(error.detail_value("keyboardVisible"), Some("true"));

    // Without the keyboard the plain not-found message stands.
    let error = refused(&by_id("inpt_email"), &snapshot(&[field()]));
    assert!(!error.message.contains("keyboard"));
    assert!(!has_detail(&error, "keyboardVisible"));
}

#[test]
fn a_cards_own_surface_over_its_text_takes_the_tap_and_an_outside_cover_refuses() {
    let card = snapshot(&[
        n(Other, (20.0, 384.0, 371.0, 72.0)).id("form-focus.entry"),
        n(Text, (36.0, 398.0, 119.0, 24.0)).parent(1).label("Form and focus"),
        n(Button, (20.0, 384.0, 371.0, 72.0)).parent(1),
    ]);
    let found = resolved(&by_value("Form and focus"), &card);
    assert_eq!(found.element.element_id, "node-3");
    assert_eq!(found.element.role, Button);
    assert_shows(&by_value("Form and focus"), "Form and focus", &card);

    // The same text under a tab bar laid over the screen from another subtree is refused.
    let tab_bar = snapshot(&[
        n(Other, (0.0, 700.0, 400.0, 60.0)).id("cell"),
        n(Text, (16.0, 716.0, 200.0, 24.0)).parent(1).label("Last row"),
        n(Button, (0.0, 690.0, 400.0, 110.0)).label("Home tab"),
    ]);
    let error = refused(&by_value("Last row"), &tab_bar);
    assert_eq!(reason(&error), Some("target_covered"));

    // A target that acts on its own is never retargeted.
    let own = snapshot(&[
        n(Other, (0.0, 100.0, 400.0, 60.0)).id("row"),
        n(Button, (16.0, 110.0, 100.0, 40.0)).parent(1).label("Inner"),
        n(Button, (0.0, 100.0, 400.0, 60.0)).parent(1).label("Surface"),
    ]);
    refused(&by_value("Inner"), &own);
}

#[test]
fn a_nameless_wrapper_is_tapped_through_the_named_control_drawn_over_it() {
    let control = || n(Button, (20.0, 300.0, 360.0, 64.0)).parent(1);
    let wrapper = || n(Other, (20.0, 300.0, 360.0, 64.0));
    let select = snapshot(&[wrapper(), control().id("form.date"), control().id("input-select.content").label("Date")]);
    let found = resolved(&by_id("form.date"), &select);
    assert_eq!(found.element.accessibility_identifier.as_deref(), Some("input-select.content"));
    assert_shows(&by_id("form.date"), "Date", &select);
    // A named control under another one is still never retargeted.
    let named = snapshot(&[wrapper(), control().id("form.date").label("Date"), control().id("other").label("Other")]);
    refused(&by_id("form.date"), &named);
}

#[test]
fn plain_nested_duplicates_resolve_to_the_outermost() {
    let tabs = snapshot(&[
        n(Other, (0.0, 0.0, 400.0, 800.0)),
        n(Other, (200.0, 100.0, 180.0, 40.0)).parent(1).id("segmented-control.button").label("Flight number"),
        n(Text, (230.0, 110.0, 120.0, 20.0)).parent(2).label("Flight number"),
    ]);
    let found = resolved(&by_label("Flight number"), &tabs);
    assert_eq!(found.element.accessibility_identifier.as_deref(), Some("segmented-control.button"));
}

#[test]
fn identical_siblings_collapse_but_real_ambiguity_remains() {
    let root = || n(Other, (0.0, 0.0, 400.0, 800.0));
    let heading = |y| n(Other, (20.0, y, 300.0, 40.0)).label("Boarding passes");
    let twice = snapshot(&[root(), heading(100.0), heading(101.0)]);
    let found = resolved(&by_label("Boarding passes"), &twice);
    assert_eq!(found.element.element_id, twice.elements[2].element_id);

    // The same name in two places on the screen is a real ambiguity.
    let open = |id, y| n(Button, (20.0, y, 300.0, 40.0)).id(id).label("Open");
    let apart = snapshot(&[root(), open("first", 100.0), open("second", 400.0)]);
    refused(&by_label("Open"), &apart);
}

#[test]
fn a_stable_id_picks_one_among_identical_elements_and_a_missing_one_is_stale() {
    let same = |y| n(Button, (20.0, y, 300.0, 40.0)).id("same");
    let s = snapshot(&[n(Other, (0.0, 0.0, 400.0, 800.0)), same(100.0), same(400.0)]);
    refused(&by_id("same"), &s);
    let second = &s.elements[2];
    let by_reference = |stable_id: &str, reference: Option<&str>| {
        query(ElementQueryFields {
            stable_id: Some(stable_id.to_owned()),
            element_reference: reference.map(str::to_owned),
            ..ElementQueryFields::default()
        })
    };
    let found = resolved(&by_reference(&second.stable_id, Some("e2")), &s);
    assert_eq!(found.element.element_id, second.element_id);
    let error = refused(&by_reference("no-such-element", None), &s);
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
    assert_eq!(reason(&error), Some("stale_ref"));
}

#[test]
fn a_shared_hit_area_keeps_the_field_the_query_named() {
    for covered in [false, true] {
        let mut seeds = vec![
            n(Other, (20.0, 300.0, 360.0, 144.0)),
            n(Other, (20.0, 300.0, 360.0, 64.0)).parent(1).id("form.origin"),
            n(Button, (20.0, 300.0, 360.0, 144.0)).parent(1).id("form.hit-area"),
        ];
        if covered {
            seeds.push(n(Button, (20.0, 300.0, 360.0, 64.0)).id("banner").label("Banner"));
        }
        let s = snapshot(&seeds);
        let q = by_id("form.origin");
        let sighting = ElementSighting::perception(&q, &s);
        if covered {
            assert_eq!(sighting.tree_covered_by.as_deref(), Some("Banner"));
            refused(&q, &s);
        } else {
            let found = resolved(&q, &s);
            assert_eq!(found.element.accessibility_identifier.as_deref(), Some("form.hit-area"));
            assert_eq!(TapHitTest::touch_point(&found.grounding), Some(ScreenPoint::new(200.0, 332.0).unwrap()));
            assert!(found.grounding.is_hit(&ElementSignature::from(&s.elements[2]), None));
            assert_eq!(sighting.grounding.as_deref(), Some(&found.grounding));
        }
    }
}

#[test]
fn a_system_dialogs_controls_are_ordinary_targets() {
    let springboard = screen(
        &[
            n(Text, (70.0, 360.0, 260.0, 40.0)).label("Allow notifications?"),
            n(Button, (57.0, 494.0, 140.0, 48.0)).label("Don’t Allow"),
            n(Button, (205.0, 494.0, 140.0, 48.0)).label("Allow"),
        ],
        Some("com.apple.springboard"),
    );
    assert_eq!(springboard.elements[0].system_owner.as_deref(), Some("com.apple.springboard"));
    let allow = resolved(&by_value("Allow"), &springboard);
    assert_eq!(allow.element.element_id, "node-3");
    // Android: the permission controller names its buttons with resource ids.
    let deny_id = "com.android.permissioncontroller:id/permission_deny_button";
    let permission = screen(
        &[
            n(Text, (40.0, 300.0, 320.0, 60.0)).label("Allow Sample to send you notifications?"),
            n(Button, (40.0, 400.0, 320.0, 48.0))
                .id("com.android.permissioncontroller:id/permission_allow_button")
                .label("Allow"),
            n(Button, (40.0, 460.0, 320.0, 48.0)).id(deny_id).label("Don’t allow"),
        ],
        Some("com.android.permissioncontroller"),
    );
    assert_eq!(resolved(&by_id(deny_id), &permission).element.element_id, "node-3");
}

#[test]
fn a_target_behind_a_system_dialog_is_a_system_overlay_not_a_miss() {
    let allow = [n(Button, (205.0, 494.0, 140.0, 48.0)).label("Allow")];
    let covered = screen(&allow, Some("com.apple.springboard"));
    let error = refused(&by_id("permissions.refresh"), &covered);
    assert_eq!(error.code, TrailErrorCode::SystemOverlayPresent);
    assert_eq!(error.detail_value("systemOwner"), Some("com.apple.springboard"));
    let error = refused(&by_id("permissions.refresh"), &snapshot(&allow));
    assert_eq!(error.code, TrailErrorCode::TargetNotFound);
}

#[test]
fn a_cover_that_stays_holds_no_touch_after_a_while() {
    let cover = |width| ElementSignature {
        role: PerceptionRole::Other,
        platform_role: "AXGroup".to_owned(),
        accessibility_identifier: None,
        label: None,
        value: None,
        frame_in_screen_points: ScreenRect::new(0.0, 0.0, width, 800.0).unwrap(),
    };
    let ceiling = ScreenCoverAge::CEILING_NANOSECONDS;
    let reserve = ScreenCoverAge::RESERVE_NANOSECONDS;
    let mut age = ScreenCoverAge::default();
    assert!(age.holds(&cover(400.0), 100, None));
    assert!(age.holds(&cover(400.0), 99 + ceiling, None));
    assert!(!age.holds(&cover(400.0), 100 + ceiling, None));
    // The next touch does not wait for the same cover again.
    assert!(!age.holds(&cover(400.0), 100 + 10 * ceiling, None));
    // Another cover, and the same one after it left or the app started again, is new.
    assert!(age.holds(&cover(401.0), 100 + 10 * ceiling, None));
    assert!(age.holds(&cover(400.0), 100 + 11 * ceiling, None));
    assert!(!age.holds(&cover(400.0), 100 + 12 * ceiling, None));
    age.clear();
    assert!(age.holds(&cover(400.0), 100 + 12 * ceiling, None));

    // It leaves the step the time to tap and settle, and never starts holding in a shorter one.
    age.clear();
    assert!(age.holds(&cover(400.0), 100, Some(101 + reserve)));
    assert!(!age.holds(&cover(400.0), 101, Some(101 + reserve)));
    age.clear();
    assert!(!age.holds(&cover(400.0), 100, Some(100 + reserve)));
}
