//! The canonical tree contract.

mod support;

use std::collections::HashSet;

use support::*;
use trail_runtime::DeviceNamespace;
use trail_tools::*;

use AccessibilityElementRole as Role;
use AccessibilityTreeDetail::{Full, Standard};
use AccessibilityTreeLayer::{Keyboard, Offscreen, System};
use DeviceNamespace::{AndroidEmulator, IosSimulator};

const IOS_KEY: u64 = (1 << 5) | (1 << 4);

fn screen() -> trail_runtime::ScreenGeometry {
    geometry(402.0, 874.0, 3.0)
}

fn options(
    detail: AccessibilityTreeDetail,
    application: Option<&str>,
    layers: &[AccessibilityTreeLayer],
) -> AccessibilityTreeOptions {
    AccessibilityTreeOptions::new(
        detail,
        application.map(str::to_owned),
        layers.iter().copied().collect::<HashSet<_>>(),
    )
    .unwrap()
}

fn document(
    payload: &AccessibilityTreePayload,
    namespace: DeviceNamespace,
    detail: AccessibilityTreeDetail,
    layers: &[AccessibilityTreeLayer],
) -> AccessibilityTreeDocument {
    AccessibilityTreeBuilder::document(payload, namespace, &options(detail, None, layers))
}

fn payload(nodes: Vec<AccessibilityNode>, application: Option<&str>) -> AccessibilityTreePayload {
    AccessibilityTreePayload::new(
        screen(),
        nodes,
        application.map(str::to_owned),
        None,
        None,
    )
    .unwrap()
}

fn labeled(index: usize, parent: Option<usize>, depth: usize, role: &str, label: &str) -> AccessibilityNodeInit {
    AccessibilityNodeInit {
        label: text(label),
        ..init(index, parent, depth, role)
    }
}

fn framed(mut source: AccessibilityNodeInit, x: f64, y: f64, width: f64, height: f64) -> AccessibilityNode {
    source.frame_in_screen_points = Some(rect(x, y, width, height));
    node(source)
}

fn app_root(label: &str) -> AccessibilityNode {
    framed(labeled(0, None, 0, "AXApplication", label), 0.0, 0.0, 402.0, 874.0)
}

fn element<'a>(
    document: &'a AccessibilityTreeDocument,
    id: &str,
) -> &'a AccessibilityTreeElement {
    flatten(&document.elements)
        .into_iter()
        .find(|element| element.id == id)
        .unwrap()
}

fn ids(document: &AccessibilityTreeDocument) -> Vec<String> {
    flatten(&document.elements)
        .into_iter()
        .map(|element| element.id.clone())
        .collect()
}

/// Application > group > group > group > [text field, button, static text]: the React Native
/// wrapper chain the design measures.
fn ios_login_payload() -> AccessibilityTreePayload {
    let field = AccessibilityNodeInit {
        label: text("CPF"),
        identifier: text("login.cpf"),
        help: text("Digite o CPF"),
        placeholder: text("000.000.000-00"),
        ..init(4, Some(3), 4, "AXTextField")
    };
    let button = AccessibilityNodeInit {
        traits_raw: Some(1),
        ..labeled(5, Some(3), 4, "AXButton", "Entrar")
    };
    payload(
        vec![
            app_root("Example App"),
            node(init(1, Some(0), 1, "AXGroup")),
            node(init(2, Some(1), 2, "AXGroup")),
            node(init(3, Some(2), 3, "AXGroup")),
            node(field),
            node(button),
            node(labeled(6, Some(3), 4, "AXStaticText", "Versão 5.12")),
        ],
        Some("com.example.app"),
    )
}

/// Status bar window (System UI) and the app window, as the Runner projects TalkBack's tree.
fn android_payload() -> AccessibilityTreePayload {
    let android = |index, parent, depth, role: &str, native: &str, owner: &str| AccessibilityNodeInit {
        enabled: Some(true),
        checkable: Some(false),
        application_id: text(owner),
        native_role: text(native),
        ..init(index, parent, depth, role)
    };
    let system = "com.android.systemui";
    let sample = "com.trail.sample";
    let frame = "android.widget.FrameLayout";
    payload(
        vec![
            node(android(0, None, 0, "FrameLayout", frame, system)),
            node(AccessibilityNodeInit {
                label: text("12:30"),
                ..android(1, Some(0), 1, "StaticText", "android.widget.TextView", system)
            }),
            node(AccessibilityNodeInit {
                label: text("Sample"),
                ..android(2, None, 0, "FrameLayout", frame, sample)
            }),
            node(AccessibilityNodeInit {
                label: text("Entrar"),
                ..android(3, Some(2), 1, "Button", "android.widget.Button", sample)
            }),
            node(AccessibilityNodeInit {
                placeholder: text("Senha"),
                focused: Some(true),
                secure: true,
                ..android(4, Some(2), 1, "TextField", "android.widget.EditText", sample)
            }),
        ],
        Some(sample),
    )
}

#[test]
fn ios_standard_collapses_empty_wrappers_and_full_keeps_them() {
    let payload = ios_login_payload();

    let standard = document(&payload, IosSimulator, Standard, &[]);
    assert_eq!(standard.collapsed_elements, Some(3));
    assert_eq!(standard.element_count, 4);
    let app = &standard.elements[0];
    assert_eq!(app.role, Role::Application);
    assert_eq!(app.label.as_deref(), Some("Example App"));
    let children: Vec<&str> = app.children.iter().map(|child| child.id.as_str()).collect();
    assert_eq!(children, ["e4", "e5", "e6"]);

    let full = document(&payload, IosSimulator, Full, &[]);
    assert_eq!(full.collapsed_elements, None);
    assert_eq!(full.element_count, 7);
    assert_eq!(full.elements[0].children[0].id, "e1");
    assert_eq!(full.elements[0].children[0].role, Role::Group);
    assert!(full.geometry.is_some());
    assert!(standard.geometry.is_none());
}

#[test]
fn ios_reading_order_counts_only_reader_stops() {
    let doc = document(&ios_login_payload(), IosSimulator, Standard, &[]);
    assert_eq!(element(&doc, "e0").reading_order, None);
    assert_eq!(element(&doc, "e4").reading_order, Some(1));
    assert_eq!(element(&doc, "e5").reading_order, Some(2));
    assert_eq!(element(&doc, "e6").reading_order, Some(3));
}

#[test]
fn ios_traits_merge_flags_and_named_bits() {
    let mask = (1u64 << 0) | (1 << 33) | (1 << 63);
    let button = AccessibilityNodeInit {
        enabled: Some(false),
        selected: Some(true),
        traits_raw: Some(mask),
        heading: Some(false),
        ..labeled(1, Some(0), 1, "AXButton", "Go")
    };
    let payload = payload(
        vec![node(labeled(0, None, 0, "AXApplication", "App")), node(button)],
        None,
    );
    let standard = document(&payload, IosSimulator, Standard, &[]);
    let full = document(&payload, IosSimulator, Full, &[]);
    assert_eq!(element(&standard, "e1").traits, ["selected", "disabled", "button"]);
    assert_eq!(
        element(&full, "e1").traits,
        ["selected", "disabled", "button", "scrollable", "bit63"]
    );
    assert_eq!(element(&full, "e1").native_role.as_deref(), Some("AXButton"));
    assert_eq!(element(&standard, "e1").native_role, None);

    let observed = standard.observed_traits;
    assert_eq!(observed[..4], ["heading", "selected", "disabled", "secure"]);
    // The iOS mask is complete where it arrives: bit 53 makes `checkable` observable too.
    assert!(observed.iter().any(|name| name == "button"));
    assert!(observed.iter().any(|name| name == "checkable"));
    assert!(!observed.iter().any(|name| name == "scrollable"));
}

#[test]
fn ios_group_with_only_a_button_trait_is_a_button_and_a_stop() {
    let group = AccessibilityNodeInit {
        traits_raw: Some(1),
        ..init(1, Some(0), 1, "AXGroup")
    };
    let toggle = AccessibilityNodeInit {
        subrole: text("AXSwitch"),
        value: text("1"),
        checkable: Some(true),
        checked: Some(true),
        ..labeled(2, Some(0), 1, "AXCheckBox", "Wi-Fi")
    };
    let payload = payload(
        vec![
            node(labeled(0, None, 0, "AXApplication", "App")),
            node(group),
            node(toggle),
        ],
        None,
    );
    let doc = document(&payload, IosSimulator, Standard, &[]);
    let elements = flatten(&doc.elements);
    assert_eq!(elements[1].role, Role::Button);
    assert_eq!(elements[1].reading_order, Some(1));
    assert_eq!(elements[2].role, Role::Switch);
    assert_eq!(elements[2].traits, ["checkable", "checked"]);
}

#[test]
fn ios_tab_bar_item_is_a_tab_and_repeated_role_descriptions_leave_standard() {
    let described = |index, parent, depth, role: &str, label: Option<&str>, description: &str| {
        AccessibilityNodeInit {
            label: label.map(str::to_owned),
            role_description: text(description),
            ..init(index, Some(parent), depth, role)
        }
    };
    let root = AccessibilityNodeInit {
        role_description: text("application"),
        ..labeled(0, None, 0, "AXApplication", "Example App")
    };
    let tab = AccessibilityNodeInit {
        subrole: text("AXTabButton"),
        value: text("1"),
        selected: Some(true),
        ..described(1, 0, 1, "AXRadioButton", Some("Início"), "tab")
    };
    let heading = AccessibilityNodeInit {
        heading: Some(true),
        ..described(2, 0, 1, "AXHeading", Some("Olá, viajante!"), "heading")
    };
    let search = AccessibilityNodeInit {
        value: text("Buscar"),
        ..described(4, 0, 1, "AXSearchField", None, "search text field")
    };
    // A keyboard key: AXButton with keyboardKey (bit 5) and playsSound (bit 4).
    let key = AccessibilityNodeInit {
        traits_raw: Some(IOS_KEY),
        ..labeled(7, Some(0), 1, "AXButton", "q")
    };
    let payload = payload(
        vec![
            node(root),
            node(tab),
            node(heading),
            node(described(3, 0, 1, "AXButton", Some("Assento 12A"), "seat")),
            node(search),
            // Settings (pt-BR): a localized description alone does not keep an empty group.
            node(described(5, 0, 1, "AXGroup", None, "Grupo")),
            node(labeled(6, Some(5), 2, "AXButton", "Geral")),
            node(key),
        ],
        None,
    );
    // Lean by default: the keyboard leaves and is counted; the keyboard layer brings it back.
    let lean = document(&payload, IosSimulator, Standard, &[]);
    assert_eq!(ids(&lean), ["e0", "e1", "e2", "e3", "e4", "e6"]);
    assert_eq!(lean.keyboard_elements, Some(1));
    let standard = document(&payload, IosSimulator, Standard, &[Keyboard]);
    assert_eq!(element(&standard, "e1").role, Role::Tab);
    assert_eq!(ids(&standard), ["e0", "e1", "e2", "e3", "e4", "e6", "e7"]);
    let descriptions: Vec<Option<&str>> = flatten(&standard.elements)
        .into_iter()
        .map(|element| element.role_description.as_deref())
        .collect();
    assert_eq!(descriptions, [None, None, None, Some("seat"), None, None, None]);
    assert_eq!(element(&standard, "e7").role, Role::Key);
    let full = document(&payload, IosSimulator, Full, &[Keyboard]);
    let descriptions: Vec<Option<&str>> = flatten(&full.elements)
        .into_iter()
        .map(|element| element.role_description.as_deref())
        .collect();
    assert_eq!(
        descriptions,
        [
            Some("application"),
            Some("tab"),
            Some("heading"),
            Some("seat"),
            Some("search text field"),
            Some("Grupo"),
            None,
            None,
        ]
    );
}

#[test]
fn standard_keeps_what_is_on_screen() {
    let list = AccessibilityNodeInit {
        identifier: text("list"),
        ..init(1, Some(0), 1, "AXGroup")
    };
    let payload = payload(
        vec![
            app_root("Example App"),
            // The list spans eight screens: its center is off screen, but its first row is not.
            framed(list, 0.0, 100.0, 402.0, 7000.0),
            framed(labeled(2, Some(1), 2, "AXButton", "Voo 1"), 0.0, 200.0, 402.0, 80.0),
            framed(labeled(3, Some(1), 2, "AXButton", "Voo 30"), 0.0, 5000.0, 402.0, 80.0),
            framed(labeled(4, Some(3), 3, "AXStaticText", "R$ 1.702"), 0.0, 5010.0, 100.0, 20.0),
            // Edge chrome whose center sits on the bottom edge counts; a center past it does not
            // (the tap would land off screen).
            framed(labeled(5, Some(0), 1, "AXButton", "Rodapé"), 0.0, 864.0, 402.0, 10.0),
        ],
        None,
    );
    let standard = document(&payload, IosSimulator, Standard, &[]);
    assert_eq!(ids(&standard), ["e0", "e1", "e2", "e5"]);
    assert_eq!(standard.offscreen_elements, Some(2));
    let order: Vec<usize> = flatten(&standard.elements)
        .into_iter()
        .filter_map(|element| element.reading_order)
        .collect();
    assert_eq!(order, [1, 2]);
    // The offscreen layer keeps the scrolled-away rows and says where they lie.
    let full = document(&payload, IosSimulator, Full, &[Offscreen]);
    assert_eq!(flatten(&full.elements).len(), 6);
    assert_eq!(full.offscreen_elements, None);
    let below: Vec<&str> = flatten(&full.elements)
        .into_iter()
        .filter(|element| element.offscreen.as_deref() == Some("below"))
        .map(|element| element.id.as_str())
        .collect();
    assert_eq!(below, ["e1", "e3", "e4"]);
    assert_eq!(element(&full, "e2").offscreen, None);
    assert_eq!(full.layers, Some(vec![Offscreen]));
    // detail=full alone does not bring them: the layer does.
    assert_eq!(
        document(&payload, IosSimulator, Full, &[]).offscreen_elements,
        Some(2)
    );
}

#[test]
fn a_covered_control_names_its_cover() {
    let search = AccessibilityNodeInit {
        identifier: text("btn_search"),
        ..labeled(1, Some(0), 1, "AXButton", "Buscar")
    };
    let tab = AccessibilityNodeInit {
        subrole: text("AXTabButton"),
        ..labeled(3, Some(0), 1, "AXRadioButton", "Buscar")
    };
    let payload = payload(
        vec![
            app_root("Example App"),
            framed(search, 24.0, 783.0, 354.0, 64.0),
            framed(labeled(2, Some(0), 1, "AXStaticText", "Total"), 24.0, 790.0, 100.0, 20.0),
            // The tab bar comes later in pre-order: drawn on top.
            framed(tab, 0.0, 784.0, 402.0, 52.0),
        ],
        None,
    );
    for detail in AccessibilityTreeDetail::ALL {
        let doc = document(&payload, IosSimulator, detail, &[]);
        assert_eq!(element(&doc, "e1").covered_by.as_deref(), Some("e3"), "{detail:?}");
        // Text is not a control: nothing to tap wrongly.
        assert_eq!(element(&doc, "e2").covered_by, None, "{detail:?}");
        assert_eq!(element(&doc, "e3").covered_by, None, "{detail:?}");
    }
}

fn tab_node(index: usize, parent: usize, depth: usize, label: &str, x: f64, width: f64) -> AccessibilityNode {
    let tab = AccessibilityNodeInit {
        subrole: text("AXTabButton"),
        ..labeled(index, Some(parent), depth, "AXRadioButton", label)
    };
    framed(tab, x, 784.0, width, 52.0)
}

#[test]
fn a_button_in_the_gap_between_tabs_is_covered_by_the_bar() {
    let search = AccessibilityNodeInit {
        identifier: text("btn_search"),
        ..labeled(1, Some(0), 1, "AXButton", "Buscar")
    };
    let payload = payload(
        vec![
            app_root("Example App"),
            // Center x 201 falls between "Buscar" and "Log-in".
            framed(search, 24.0, 783.0, 354.0, 64.0),
            framed(init(2, Some(0), 1, "AXGroup"), 0.0, 0.0, 402.0, 874.0),
            tab_node(3, 2, 2, "Início", 32.0, 44.0),
            tab_node(4, 2, 2, "Buscar", 92.0, 90.0),
            tab_node(5, 2, 2, "Log-in", 220.0, 70.0),
        ],
        None,
    );
    let doc = document(&payload, IosSimulator, Full, &[]);
    assert_eq!(element(&doc, "e1").covered_by.as_deref(), Some("e3"));
    // Tabs of one bar never cover each other.
    for tab in ["e3", "e4", "e5"] {
        assert_eq!(element(&doc, tab).covered_by, None, "{tab}");
    }
}

#[test]
fn a_bar_item_reported_as_button_is_part_of_the_bar() {
    let item = |index: usize, role: &str, x: f64, width: f64| {
        let source = AccessibilityNodeInit {
            subrole: (role == "AXRadioButton").then(|| "AXTabButton".to_owned()),
            ..labeled(index, Some(0), 1, role, &format!("tab {index}"))
        };
        framed(source, x, 784.0, width, 52.0)
    };
    let add = AccessibilityNodeInit {
        identifier: text("btn_add_trip"),
        ..labeled(1, Some(0), 1, "AXButton", "Comprar passagem")
    };
    let payload = payload(
        vec![
            app_root("Example App"),
            framed(add, 330.0, 790.0, 48.0, 60.0),
            item(2, "AXButton", 32.0, 44.0),
            item(3, "AXRadioButton", 80.3, 44.0),
            item(4, "AXButton", 132.7, 44.0),
            item(5, "AXRadioButton", 185.0, 136.7),
            item(6, "AXRadioButton", 326.0, 44.0),
        ],
        None,
    );
    let doc = document(&payload, IosSimulator, Full, &[]);
    for member in ["e2", "e3", "e4", "e5", "e6"] {
        assert_eq!(element(&doc, member).covered_by, None, "{member}");
    }
    // Content under the bar stays covered by it.
    assert!(element(&doc, "e1").covered_by.is_some());
}

fn number_field() -> AccessibilityNode {
    let field = AccessibilityNodeInit {
        identifier: text("inpt_number"),
        ..init(1, Some(0), 1, "AXTextField")
    };
    framed(field, 16.0, 640.0, 370.0, 44.0)
}

fn keyboard_key(index: usize, parent: usize, depth: usize, label: &str) -> AccessibilityNodeInit {
    AccessibilityNodeInit {
        traits_raw: Some(IOS_KEY),
        ..labeled(index, Some(parent), depth, "AXButton", label)
    }
}

#[test]
fn a_field_under_the_keyboard_names_the_keyboard() {
    let payload = payload(
        vec![
            app_root("Example App"),
            number_field(),
            framed(init(2, Some(0), 1, "AXKeyboard"), 0.0, 560.0, 402.0, 314.0),
            framed(keyboard_key(3, 2, 2, "t"), 0.0, 640.0, 201.0, 44.0),
        ],
        None,
    );
    // Lean: the keyboard is left out, so the field names it instead of an id it cannot find.
    let lean = document(&payload, IosSimulator, Standard, &[]);
    assert_eq!(element(&lean, "e1").covered_by.as_deref(), Some("keyboard"));
    for detail in AccessibilityTreeDetail::ALL {
        let doc = document(&payload, IosSimulator, detail, &[Keyboard]);
        assert_eq!(element(&doc, "e1").covered_by.as_deref(), Some("e2"), "{detail:?}");
        // The keyboard and its keys are the cover, never covered by each other.
        assert_eq!(element(&doc, "e3").covered_by, None, "{detail:?}");
    }
}

#[test]
fn loose_keys_cover_a_field_as_one_keyboard_surface() {
    // Keys hang from the application, no AXKeyboard container.
    let payload = payload(
        vec![
            app_root("Example App"),
            number_field(),
            framed(keyboard_key(2, 0, 1, "q"), 4.0, 580.0, 36.0, 46.0),
            framed(keyboard_key(3, 0, 1, "t"), 360.0, 700.0, 36.0, 46.0),
        ],
        None,
    );
    for detail in AccessibilityTreeDetail::ALL {
        let doc = document(&payload, IosSimulator, detail, &[Keyboard]);
        // The field's point falls in the gap between keys: the joined keyboard still covers it.
        assert_eq!(element(&doc, "e1").covered_by.as_deref(), Some("e2"), "{detail:?}");
        assert_eq!(element(&doc, "e2").covered_by, None, "{detail:?}");
        assert_eq!(element(&doc, "e3").covered_by, None, "{detail:?}");
    }
}

#[test]
fn unnamed_keyboard_parts_leave_with_it() {
    // Suggestion buttons and the area under the keys hang from the application with no name;
    // "Concluído" is the app's own bar above the keyboard, "Linha" a named row of the app the
    // keyboard hides, and the unnamed card ends above it.
    let key = |index, x, y| {
        framed(keyboard_key(index, 0, 1, "q"), x, y, 36.0, 46.0)
    };
    let nodes = vec![
        app_root("Sample"),
        framed(labeled(1, Some(0), 1, "AXButton", "Concluído"), 300.0, 500.0, 90.0, 44.0),
        framed(init(2, Some(0), 1, "AXButton"), 0.0, 546.0, 134.0, 44.0),
        framed(init(3, Some(0), 1, "AXGenericElement"), 0.0, 590.0, 402.0, 284.5),
        framed(labeled(4, Some(0), 1, "AXStaticText", "Linha"), 16.0, 700.0, 200.0, 20.0),
        framed(init(5, Some(0), 1, "AXGroup"), 24.0, 502.0, 354.0, 72.0),
        key(6, 4.0, 600.0),
        key(7, 362.0, 600.0),
        key(8, 100.0, 780.0),
    ];
    let identified = AccessibilityTreePayload::new(
        screen(),
        nodes.clone(),
        None,
        None,
        Some(rect(0.0, 546.0, 402.0, 328.0)),
    )
    .unwrap();
    let lean = document(&identified, IosSimulator, Full, &[]);
    assert_eq!(ids(&lean), ["e0", "e1", "e4", "e5"]);
    assert_eq!(lean.keyboard_elements, Some(5));

    // Without the keyboard's identity the unnamed parts are content: never guessed by position.
    let unidentified = document(&payload(nodes, None), IosSimulator, Full, &[]);
    assert_eq!(ids(&unidentified), ["e0", "e1", "e2", "e3", "e4", "e5"]);
    assert_eq!(unidentified.keyboard_elements, Some(3));
}

#[test]
fn a_system_surface_with_a_control_stays() {
    let system = "com.android.systemui";
    let sample = "com.trail.sample";
    let owned = |index, parent, depth, role: &str, label: Option<&str>, owner: &str| {
        node(AccessibilityNodeInit {
            label: label.map(str::to_owned),
            enabled: Some(true),
            application_id: text(owner),
            ..init(index, parent, depth, role)
        })
    };
    let payload = payload(
        vec![
            owned(0, None, 0, "FrameLayout", None, system),
            owned(1, Some(0), 1, "StaticText", Some("12:30"), system),
            owned(2, None, 0, "FrameLayout", None, system),
            owned(3, Some(2), 1, "Button", Some("Start now"), system),
            owned(4, None, 0, "FrameLayout", Some("Sample"), sample),
        ],
        Some(sample),
    );
    let lean = document(&payload, AndroidEmulator, Standard, &[]);
    let labels: Vec<&str> = flatten(&lean.elements)
        .into_iter()
        .filter_map(|element| element.label.as_deref())
        .collect();
    assert_eq!(labels, ["Start now", "Sample"]);
    assert_eq!(lean.system_elements, Some(2));
}

#[test]
fn android_roles_stops_and_owner() {
    // Lean by default: the status bar (SystemUI over the app) leaves and is counted.
    let lean = document(&android_payload(), AndroidEmulator, Full, &[]);
    assert_eq!(lean.system_elements, Some(2));
    assert!(
        !flatten(&lean.elements)
            .iter()
            .any(|element| element.application_id.as_deref() == Some("com.android.systemui"))
    );
    let doc = document(&android_payload(), AndroidEmulator, Full, &[System]);
    assert_eq!(doc.platform, "android");
    assert_eq!(doc.application_id.as_deref(), Some("com.trail.sample"));
    let elements = flatten(&doc.elements);
    let roles: Vec<Role> = elements.iter().map(|element| element.role).collect();
    assert_eq!(roles, [Role::Group, Role::Text, Role::Group, Role::Button, Role::TextField]);
    let order: Vec<Option<usize>> = elements.iter().map(|element| element.reading_order).collect();
    assert_eq!(order, [Some(1), Some(2), Some(3), Some(4), Some(5)]);
    assert_eq!(elements[0].application_id.as_deref(), Some("com.android.systemui"));
    assert_eq!(elements[1].application_id.as_deref(), Some("com.android.systemui"));
    assert_eq!(elements[2].application_id, None);
    assert_eq!(elements[3].native_role.as_deref(), Some("android.widget.Button"));
    assert_eq!(elements[4].traits, ["focused", "secure"]);
    assert_eq!(elements[4].placeholder.as_deref(), Some("Senha"));
}

#[test]
fn application_filter_removes_other_apps_and_counts() {
    let doc = AccessibilityTreeBuilder::document(
        &android_payload(),
        AndroidEmulator,
        &options(Full, Some("com.trail.sample"), &[System]),
    );
    let filter = doc.filter.clone().unwrap();
    assert_eq!(filter.application_id, "com.trail.sample");
    assert_eq!(filter.excluded_elements, 2);
    assert_eq!(doc.element_count, 3);
    let roots: Vec<&str> = doc.elements.iter().map(|element| element.id.as_str()).collect();
    assert_eq!(roots, ["e2"]);
    let order: Vec<Option<usize>> = flatten(&doc.elements)
        .into_iter()
        .map(|element| element.reading_order)
        .collect();
    assert_eq!(order, [Some(1), Some(2), Some(3)]);
}

#[test]
fn android_without_heading_does_not_claim_it_observed() {
    let doc = document(&android_payload(), AndroidEmulator, Standard, &[]);
    let observed = |name: &str| doc.observed_traits.iter().any(|known| known == name);
    assert!(!observed("heading"));
    assert!(observed("checkable"));
    assert!(!observed("button"));
}

#[test]
fn frames_are_viewport_relative_with_four_decimals() {
    let normalized = AccessibilityTreeBuilder::normalized(
        &rect(16.6666, 900.0, 368.3333, 44.3333),
        &rect(0.0, 0.0, 402.0, 874.0),
    )
    .unwrap();
    assert_eq!(normalized.x, 0.0415);
    assert_eq!(normalized.y, 1.0297);
    assert_eq!(normalized.width, 0.9163);
    assert_eq!(normalized.height, 0.0507);
}

#[test]
fn json_leaves_out_nil_empty_and_default_keys() {
    let doc = document(&ios_login_payload(), IosSimulator, Standard, &[]);
    let json = serde_json::to_string(&doc).unwrap();
    assert!(!json.contains("\"children\":[]"));
    assert!(!json.contains("\"traits\":[]"));
    assert!(!json.contains("nativeRole"));
    assert!(!json.contains("\"filter\""));
    assert!(!json.contains("\"truncation\""));
    assert!(json.contains("\"applicationId\":\"com.example.app\""));
    assert!(json.contains("\"collapsedElements\":3"));

    let decoded: AccessibilityTreeDocument = serde_json::from_str(&json).unwrap();
    assert_eq!(decoded, doc);

    // The full document also carries the screen geometry, and reads back.
    let full = document(&ios_login_payload(), IosSimulator, Full, &[]);
    let decoded: AccessibilityTreeDocument =
        serde_json::from_str(&serde_json::to_string(&full).unwrap()).unwrap();
    assert_eq!(decoded, full);
}

#[test]
fn truncation_reason_crosses_to_the_document() {
    let payload = AccessibilityTreePayload::new(
        screen(),
        vec![node(labeled(0, None, 0, "AXApplication", "App"))],
        text("a.b"),
        text("node_limit"),
        None,
    )
    .unwrap();
    assert_eq!(
        document(&payload, IosSimulator, Standard, &[]).truncation.as_deref(),
        Some("node_limit")
    );
}

#[test]
fn application_filter_must_be_a_bounded_identifier() {
    for filter in [String::new(), "a".repeat(256)] {
        assert!(
            AccessibilityTreeOptions::new(Standard, Some(filter), HashSet::new()).is_err()
        );
    }
}

#[test]
fn the_android_input_method_window_is_the_keyboard() {
    let settings = "com.android.settings";
    let ime = "com.google.android.inputmethod.latin";
    let keyboard_node = |mut source: AccessibilityNodeInit, owner: &str, native: &str, frame| {
        source.enabled = Some(true);
        source.application_id = text(owner);
        source.native_role = text(native);
        source.frame_in_screen_points = Some(frame);
        node(source)
    };
    let field = AccessibilityNodeInit {
        focused: Some(true),
        ..labeled(0, None, 0, "TextField", "Search settings")
    };
    let nodes = vec![
        keyboard_node(field, settings, "android.widget.EditText", rect(0.0, 40.0, 412.0, 56.0)),
        keyboard_node(
            init(1, None, 0, "trail:Keyboard"),
            ime,
            "android.widget.FrameLayout",
            rect(0.0, 600.0, 412.0, 315.0),
        ),
        keyboard_node(
            labeled(2, Some(1), 1, "View", "q"),
            ime,
            "android.view.View",
            rect(0.0, 700.0, 41.0, 56.0),
        ),
        keyboard_node(
            labeled(3, Some(1), 1, "View", "Use voice typing"),
            ime,
            "android.view.View",
            rect(360.0, 610.0, 48.0, 48.0),
        ),
    ];
    let payload = AccessibilityTreePayload::new(
        geometry(412.0, 915.0, 2.625),
        nodes,
        text(settings),
        None,
        None,
    )
    .unwrap();

    let labels = |doc: &AccessibilityTreeDocument| -> Vec<String> {
        flatten(&doc.elements)
            .into_iter()
            .filter_map(|element| element.label.clone())
            .collect()
    };
    let lean = document(&payload, AndroidEmulator, Standard, &[]);
    assert_eq!(labels(&lean), ["Search settings"]);
    assert_eq!(lean.keyboard_elements, Some(3));

    let full = document(&payload, AndroidEmulator, Full, &[Keyboard]);
    assert_eq!(labels(&full), ["Search settings", "q", "Use voice typing"]);
    let unnamed = flatten(&full.elements)
        .into_iter()
        .find(|element| element.label.is_none())
        .unwrap();
    assert_eq!(unnamed.role, Role::Keyboard);
}

#[test]
fn an_app_view_named_keyboard_stays_content() {
    let owned = |source: AccessibilityNodeInit, native: &str, y: f64, width: f64, height: f64| {
        let mut source = source;
        source.enabled = Some(true);
        source.application_id = text("com.bank");
        source.native_role = text(native);
        framed(source, 0.0, y, width, height)
    };
    let payload = AccessibilityTreePayload::new(
        geometry(412.0, 915.0, 2.625),
        vec![
            owned(init(0, None, 0, "Keyboard"), "com.bank.pin.Keyboard", 600.0, 412.0, 315.0),
            owned(
                labeled(1, Some(0), 1, "Button", "1"),
                "android.widget.Button",
                700.0,
                137.0,
                56.0,
            ),
        ],
        text("com.bank"),
        None,
        None,
    )
    .unwrap();
    let lean = document(&payload, AndroidEmulator, Standard, &[]);
    let labels: Vec<&str> = flatten(&lean.elements)
        .into_iter()
        .filter_map(|element| element.label.as_deref())
        .collect();
    assert_eq!(labels, ["1"]);
    assert_eq!(lean.keyboard_elements, None);
}
