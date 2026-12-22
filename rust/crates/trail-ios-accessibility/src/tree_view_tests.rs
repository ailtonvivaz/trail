use trail_runtime::ScreenRect;

use super::*;

use IosAccessibilityTreeView::{Assistive, Automation};

fn rect(x: f64, y: f64, width: f64, height: f64) -> ScreenRect {
    ScreenRect::new(x, y, width, height).expect("a valid rectangle")
}

#[test]
fn the_automation_view_is_xctests_client_type_and_the_assistive_one_keeps_the_translators() {
    assert_eq!(Automation.client_type(), Some(2));
    assert_eq!(Assistive.client_type(), None);
}

#[test]
fn only_the_assistive_view_recovers_children_by_probing() {
    assert!(Assistive.recovers_children_by_probing());
    assert!(!Automation.recovers_children_by_probing());
}

#[test]
fn under_a_whole_element_only_controls_are_kept() {
    let view = Automation;
    for role in ["AXButton", "AXStaticText", "AXHeading", "AXTextField", "AXRadioButton"] {
        assert!(view.makes_whole_role(Some(role)), "{role}");
    }
    for role in [Some("AXGroup"), Some("AXScrollArea"), Some("AXApplication"), Some("AXImage"), None] {
        assert!(!view.makes_whole_role(role), "{role:?}");
    }
    let inside = IosAccessibilityWholeContext { inside_whole: true, ..Default::default() };
    let under = |whole_label| IosAccessibilityWholeContext { whole_label: Some(whole_label), ..inside };
    assert!(view.keeps(Some("AXStaticText"), None, None, Default::default()));
    for part in ["AXStaticText", "AXImage", "AXGroup"] {
        assert!(!view.keeps(Some(part), None, None, inside), "{part}");
    }
    assert!(view.keeps(Some("AXButton"), None, None, inside));
    assert!(view.keeps(Some("AXLink"), None, None, inside));
    // A control repeating its whole's label is the same control drawn twice.
    assert!(!view.keeps(Some("AXButton"), Some("Explorar"), None, under("Explorar")));
    assert!(view.keeps(Some("AXButton"), Some("Ditado"), None, under("Mapas da Apple")));
    let outside = IosAccessibilityWholeContext { inside_whole: false, ..under("Explorar") };
    assert!(view.keeps(Some("AXButton"), Some("Explorar"), None, outside));
    assert!(view.keeps(Some("AXButton"), Some(""), None, under("")));
    // The inner one alone carries the testID: it stays, the id must keep resolving.
    assert!(view.keeps(Some("AXButton"), Some("Continuar"), Some("checkout.continue"), under("Continuar")));
    assert!(!view.keeps(
        Some("AXButton"),
        Some("Casa, Adicionar"),
        Some("IconImage-TitleLabel"),
        IosAccessibilityWholeContext { whole_identified: true, ..under("Casa, Adicionar") }
    ));
    assert!(Assistive.keeps(Some("AXStaticText"), None, None, inside));
    assert!(!Assistive.makes_whole_role(Some("AXButton")));
    // An unnamed button wrapper carries no label of its own, so it must not swallow its
    // children's text in the automation tree.
    for label in [None, Some(""), Some("   ")] {
        assert!(!view.makes_whole(Some("AXButton"), label), "{label:?}");
    }
    assert!(view.makes_whole(Some("AXButton"), Some("Continuar")));
    assert!(view.makes_whole(Some("AXTextField"), None));
    // The same for an unnamed static text that wraps a whole screen.
    assert!(!view.makes_whole(Some("AXStaticText"), None));
    assert!(!view.makes_whole(Some("AXHeading"), Some("")));
    assert!(view.makes_whole(Some("AXStaticText"), Some("Total")));
}

#[test]
fn the_automation_view_probes_only_a_big_empty_container() {
    let screen = rect(0.0, 0.0, 402.0, 874.0);
    assert!(Automation.probes_empty_container(Some("AXGroup"), 0, screen, screen));
    assert!(!Automation.probes_empty_container(Some("AXGroup"), 2, screen, screen));
    assert!(!Automation.probes_empty_container(Some("AXGroup"), 0, rect(0.0, 0.0, 40.0, 40.0), screen));
    assert!(!Automation.probes_empty_container(Some("AXButton"), 0, screen, screen));
    assert!(!Assistive.probes_empty_container(Some("AXGroup"), 0, screen, screen));
}

fn indicator(frame: ScreenRect, parent_role: &str, parent: ScreenRect) -> bool {
    Automation.is_scroll_indicator(IosAccessibilitySliderPlace {
        role: Some("AXSlider"),
        frame: Some(frame),
        parent_role: Some(parent_role),
        parent_frame: Some(parent),
        ..Default::default()
    })
}

#[test]
fn a_scroll_indicator_is_told_from_a_slider_by_its_place_along_the_scroll_areas_edge() {
    let area = rect(41.0, 258.0, 320.0, 194.0);
    // Measured in Maps: vertical and horizontal indicators.
    let vertical = rect(328.0, 258.0, 30.0, 194.0);
    let horizontal = rect(41.0, 419.0, 320.0, 30.0);
    assert!(indicator(vertical, "AXScrollArea", area));
    // The app named it: a real slider wherever it sits.
    let place = IosAccessibilitySliderPlace {
        role: Some("AXSlider"),
        identifier: Some("player.scrubber"),
        frame: Some(vertical),
        parent_role: Some("AXScrollArea"),
        parent_frame: Some(area),
        content_frame: None,
    };
    assert!(!Automation.is_scroll_indicator(place));
    assert!(indicator(horizontal, "AXScrollArea", area));
    // Measured in a React Native app: inset at both ends, against the bottom edge.
    let app_area = rect(0.0, 62.0, 402.0, 778.0);
    assert!(indicator(rect(28.0, 807.0, 346.0, 30.0), "AXScrollArea", app_area));
    // A real slider in the content: not against the area's edge.
    assert!(!indicator(rect(60.0, 300.0, 260.0, 30.0), "AXScrollArea", area));
    // Measured in Maps' sheet and Settings: the parent is a plain group.
    let sheet = rect(8.0, 489.0, 386.0, 377.0);
    assert!(indicator(rect(362.0, 525.0, 29.0, 289.0), "AXGroup", sheet));
    assert!(indicator(rect(60.0, 834.0, 282.0, 29.0), "AXGroup", sheet));
    let settings = rect(0.0, 0.0, 402.0, 874.0);
    assert!(indicator(rect(369.0, 116.0, 30.0, 696.0), "AXGroup", settings));
    // A slider in its own row sits near the row's bottom but the row is barely thicker.
    let row = rect(16.0, 300.0, 370.0, 44.0);
    let row_slider = rect(60.0, 307.0, 300.0, 30.0);
    // A declared scroll area: a thin carousel, and a bar inset under the sheet's header.
    let carousel = rect(24.0, 744.0, 354.0, 72.0);
    let carousel_bar = rect(28.0, 783.0, 346.0, 30.0);
    assert!(indicator(carousel_bar, "AXScrollArea", carousel));
    assert!(!indicator(carousel_bar, "AXGroup", carousel));
    let modes = rect(8.0, 595.0, 386.0, 271.0);
    assert!(indicator(rect(362.0, 662.0, 29.0, 152.0), "AXScrollArea", modes));
    // Keyboard up: the area reads to the screen's bottom, the bar sits at its cards' bottom.
    let stretched = rect(24.0, 502.0, 354.0, 372.0);
    let cards = rect(24.0, 502.0, 884.0, 72.0);
    let raised_bar = rect(62.0, 541.0, 278.0, 30.0);
    assert!(Automation.is_scroll_indicator(IosAccessibilitySliderPlace {
        role: Some("AXSlider"),
        frame: Some(raised_bar),
        parent_role: Some("AXScrollArea"),
        parent_frame: Some(stretched),
        content_frame: Some(cards),
        identifier: None,
    }));
    assert!(!indicator(raised_bar, "AXScrollArea", stretched));
    // Right to left: the vertical bar against the leading edge.
    assert!(indicator(rect(3.0, 116.0, 30.0, 696.0), "AXGroup", settings));
    assert!(!indicator(row_slider, "AXGroup", row));
    assert!(!Automation.is_scroll_indicator(IosAccessibilitySliderPlace {
        role: Some("AXButton"),
        frame: Some(vertical),
        parent_role: Some("AXScrollArea"),
        parent_frame: Some(area),
        ..Default::default()
    }));
    assert!(!Assistive.is_scroll_indicator(IosAccessibilitySliderPlace {
        role: Some("AXSlider"),
        frame: Some(vertical),
        parent_role: Some("AXScrollArea"),
        parent_frame: Some(area),
        ..Default::default()
    }));
}
