use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_ios_shared::IosAccessibilityCandidate;
use trail_runtime::{
    AgentPerceptionProjector, ElementQuery, ElementQueryFields, ElementQueryResolver, PerceptionProvenance,
    PerceptionRequest, PerceptionRole, PerceptionSnapshotBuilder, PlatformPerceptionObservation, ScreenPoint,
    ScreenRect,
};

use super::{geometry, rect};
use crate::{
    IosAccessibilityPerceptionMapper as Mapper, IosAccessibilityTree, IosAccessibilityTreeNode,
    IosSimulatorProcessIdentity as Identity,
};

const SPRING_BOARD: &str = "com.apple.springboard";
const KEY_TRAITS: u64 = 0x2_0000_0030;

fn node(index: usize, parent: Option<usize>, role: &str, label: Option<&str>) -> IosAccessibilityTreeNode {
    IosAccessibilityTreeNode {
        index,
        parent_index: parent,
        candidate: IosAccessibilityCandidate {
            role: Some(role.to_owned()),
            label: label.map(str::to_owned),
            frame_in_screen_points: Some(rect(0.0, index as f64 * 40.0, 400.0, 40.0)),
            activation_point_in_screen_points: Some(ScreenPoint::new(200.0, index as f64 * 40.0 + 20.0).unwrap()),
            enabled: Some(true),
            ..Default::default()
        },
        process_id: Some(10),
        ..Default::default()
    }
}

trait Node {
    fn identifier(self, identifier: &str) -> Self;
    fn pid(self, pid: i32) -> Self;
    fn traits(self, traits: u64) -> Self;
    fn owner(self, owner: &str) -> Self;
    fn frame(self, frame: ScreenRect) -> Self;
}

impl Node for IosAccessibilityTreeNode {
    fn identifier(mut self, identifier: &str) -> Self {
        self.candidate.identifier = Some(identifier.to_owned());
        self
    }

    fn pid(mut self, pid: i32) -> Self {
        self.process_id = Some(pid);
        self
    }

    fn traits(mut self, traits: u64) -> Self {
        self.traits_raw = Some(traits);
        self
    }

    fn owner(mut self, owner: &str) -> Self {
        self.application_id = Some(owner.to_owned());
        self
    }

    fn frame(mut self, frame: ScreenRect) -> Self {
        self.candidate.frame_in_screen_points = Some(frame);
        self
    }
}

fn tree(nodes: Vec<IosAccessibilityTreeNode>, pid: i32, root: Option<&str>) -> IosAccessibilityTree {
    let mut tree = IosAccessibilityTree::new(geometry(402.0, 874.0), nodes, Some(pid), None);
    tree.root_bundle_identifier = root.map(str::to_owned);
    tree
}

fn labels(observation: &PlatformPerceptionObservation) -> Vec<Option<&str>> {
    observation.nodes.iter().map(|node| node.label.as_deref()).collect()
}

fn roles(observation: &PlatformPerceptionObservation) -> Vec<PerceptionRole> {
    observation.nodes.iter().map(|node| node.role).collect()
}

#[test]
fn a_secure_trait_alone_withholds_the_simulator_field_value_and_marks_it_secure() {
    let mut field = node(1, Some(0), "AXTextField", None).identifier("field").traits(1 << 24);
    field.candidate.value = Some("hidden".to_owned());
    let tree =
        tree(vec![node(0, None, "AXApplication", None).owner("com.example.app"), field], 10, Some("com.example.app"));
    let observation = Mapper::observation(&tree, "com.example.app").unwrap();
    assert_eq!(observation.nodes[1].role, PerceptionRole::SecureTextField);
    assert_eq!(observation.nodes[1].value, None);
}

#[test]
fn perception_drops_another_applications_nodes_marks_keys_and_reports_focus_only_on_text_fields() {
    let mut name = node(1, Some(0), "AXTextField", None).identifier("name");
    name.candidate.value = Some("Ana".to_owned());
    name.candidate.focused = Some(true);
    let mut save = node(2, Some(0), "AXButton", Some("Save"));
    save.candidate.focused = Some(false);
    let tree = tree(
        vec![
            node(0, None, "AXApplication", Some("Sample")).owner("app.sample"),
            name,
            save,
            node(3, Some(0), "AXGroup", Some("Status bar")).pid(99).owner(SPRING_BOARD),
            node(4, Some(3), "AXStaticText", Some("14:30")).pid(99).owner(SPRING_BOARD),
            node(5, Some(0), "AXButton", Some("Q")).traits(KEY_TRAITS),
        ],
        10,
        Some("app.sample"),
    );
    let observation = Mapper::observation(&tree, "app.sample").unwrap();
    assert_eq!(labels(&observation), [Some("Sample"), None, Some("Save"), Some("Q")]);
    assert_eq!(observation.nodes.iter().map(|node| node.index).collect::<Vec<_>>(), [0, 1, 2, 3]);
    assert_eq!(observation.nodes[1].focused, Some(true));
    assert_eq!(observation.nodes[2].focused, None);
    assert_eq!(observation.nodes[3].role, PerceptionRole::Key);
    assert_eq!(observation.keyboard_visible, Some(true));
    assert!(!observation.truncated);
    assert!(observation.nodes.iter().all(|node| node.system_owner.is_none()));
    assert!(observation.nodes[2].activation_point_in_screen_points.is_some());
}

#[test]
fn the_keyboard_is_the_keys_container_rising_from_the_screens_bottom_suggestion_bar_included() {
    use PerceptionRole as Role;
    let screen = rect(0.0, 0.0, 402.0, 874.0);
    let bottom = 874.0;
    let host = rect(0.0, bottom - 328.0, 402.0, 328.0);
    let bar = rect(0.0, bottom - 328.0, 402.0, 44.0);
    let layout = rect(0.0, bottom - 284.0, 402.0, 226.0);
    let key = |x| rect(x, bottom - 280.0, 40.0, 50.0);
    let root = || node(0, None, "AXApplication", Some("Sample")).owner("app.sample").frame(screen);
    let mut name = node(1, Some(0), "AXTextField", None).identifier("name").frame(rect(0.0, 100.0, 100.0, 40.0));
    name.candidate.focused = Some(true);
    let keyboard = tree(
        vec![
            root(),
            name,
            node(2, Some(0), "AXGroup", None).identifier("inputView").frame(rect(
                0.0,
                host.y - 0.3,
                402.0,
                host.height + 0.3,
            )),
            node(3, Some(0), "AXGroup", None).frame(screen),
            node(4, Some(3), "AXGroup", None).frame(host),
            node(5, Some(4), "AXGroup", Some("Typing Predictions")).frame(bar),
            node(6, Some(5), "AXButton", None).frame(bar),
            node(7, Some(4), "AXGroup", None).frame(layout),
            node(8, Some(7), "AXButton", Some("q")).traits(KEY_TRAITS).frame(key(0.0)),
            node(9, Some(7), "AXButton", Some("w")).traits(KEY_TRAITS).frame(key(40.0)),
        ],
        10,
        Some("app.sample"),
    );
    let observation = Mapper::observation(&keyboard, "app.sample").unwrap();
    // The empty `inputView` the app keeps where the keyboard is drawn is the keyboard's place.
    assert_eq!(
        roles(&observation),
        [
            Role::Application,
            Role::TextField,
            Role::Keyboard,
            Role::Other,
            Role::Keyboard,
            Role::Other,
            Role::Button,
            Role::Other,
            Role::Key,
            Role::Key,
        ]
    );
    // The tree view asks the same identity for the keyboard's frame.
    assert_eq!(Mapper::keyboard_frame(&keyboard), Some(host));

    // An app's own keypad in the middle of the screen is not the system keyboard.
    let pin = tree(
        vec![
            root(),
            node(1, Some(0), "AXGroup", None).frame(rect(0.0, 300.0, 402.0, 200.0)),
            node(2, Some(1), "AXButton", Some("1")).traits(KEY_TRAITS).frame(rect(0.0, 300.0, 40.0, 50.0)),
            node(3, Some(1), "AXButton", Some("2")).traits(KEY_TRAITS).frame(rect(40.0, 300.0, 40.0, 50.0)),
        ],
        10,
        Some("app.sample"),
    );
    assert!(!roles(&Mapper::observation(&pin, "app.sample").unwrap()).contains(&Role::Keyboard));
    assert_eq!(Mapper::keyboard_frame(&pin), None);

    // A read that names the keyboard gives its frame directly.
    let named = tree(
        vec![
            root(),
            node(1, Some(0), "AXKeyboard", None).frame(host),
            node(2, Some(1), "AXButton", Some("q")).traits(KEY_TRAITS).frame(key(0.0)),
        ],
        10,
        Some("app.sample"),
    );
    assert_eq!(Mapper::keyboard_frame(&named), Some(host));
}

fn alert(nodes: &[(&str, &str, Option<&str>)]) -> IosAccessibilityTree {
    let mut all = vec![node(0, None, "AXApplication", Some(" ")).pid(7)];
    for (offset, &(role, label, identifier)) in nodes.iter().enumerate() {
        let mut child = node(offset + 1, Some(0), role, Some(label)).pid(7);
        child.candidate.identifier = identifier.map(str::to_owned);
        all.push(child);
    }
    tree(all, 7, Some(SPRING_BOARD))
}

#[test]
fn spring_board_in_front_of_the_app_is_a_system_window_with_ordinary_elements() {
    let tree = alert(&[
        ("AXStaticText", "“Sample” Deseja Enviar Notificações", None),
        ("AXStaticText", "As notificações podem incluir alertas.", None),
        ("AXButton", "Não Permitir", None),
        ("AXButton", "Permitir", None),
    ]);
    let observation = Mapper::observation(&tree, "app.sample").unwrap();
    assert_eq!(observation.nodes.len(), 5);
    assert_eq!(observation.nodes[0].role, PerceptionRole::Window);
    assert_eq!(observation.nodes[0].system_owner.as_deref(), Some(SPRING_BOARD));
    assert!(observation.nodes[0].frame_in_screen_points.width > 0.0);
    assert!(observation.nodes[1..].iter().all(|n| n.parent_index == Some(0) && n.system_owner.is_none()));
    let buttons: Vec<_> = observation
        .nodes
        .iter()
        .filter(|node| node.role == PerceptionRole::Button)
        .map(|node| node.label.as_deref())
        .collect();
    assert_eq!(buttons, [Some("Não Permitir"), Some("Permitir")]);

    // The snapshot carries them, and the one resolver targets them by text like the app's own.
    let snapshot = PerceptionSnapshotBuilder::build(
        observation,
        &PerceptionRequest::new("app.sample").unwrap(),
        PerceptionProvenance {
            snapshot_id: "snapshot".to_owned(),
            device_id: DeviceId::new(DeviceNamespace::IosSimulator, "device").unwrap(),
            session_id: "session".to_owned(),
            generation: 1,
            mutation_sequence: 0,
            captured_at_monotonic_nanoseconds: 1,
        },
    )
    .unwrap();
    let query =
        ElementQuery::new(ElementQueryFields { value: Some("Permitir".to_owned()), ..Default::default() }).unwrap();
    let allow = ElementQueryResolver::resolve(&query, &snapshot).unwrap();
    assert_eq!(allow.element.element_id, "node-4");
    let agent = AgentPerceptionProjector::default().project(&snapshot);
    assert_eq!(agent.elements.first().and_then(|e| e.system_owner.as_deref()), Some(SPRING_BOARD));
    assert!(agent.elements.iter().any(|e| e.label.as_deref() == Some("Permitir") && e.role == PerceptionRole::Button));
}

// Camera permission, iOS 27.2: the buttons carry TCC identifiers that are not their labels.
#[test]
fn a_permission_alert_whose_buttons_carry_system_identifiers_is_still_an_alert() {
    let tree = alert(&[
        ("AXStaticText", "Permitir que o app Example App acesse a câmera?", None),
        ("AXButton", "Não Permitir", Some("kTCCServiceCamera-deny-button")),
        ("AXButton", "Permitir", Some("kTCCServiceCamera-allow-button")),
    ]);
    let observation = Mapper::observation(&tree, "app.sample").unwrap();
    assert_eq!(observation.nodes[0].system_owner.as_deref(), Some(SPRING_BOARD));
    assert!(observation.nodes.iter().any(|node| node.role == PerceptionRole::Button
        && node.accessibility_identifier.as_deref() == Some("kTCCServiceCamera-allow-button")));
}

#[test]
fn spring_board_in_front_with_no_button_is_not_an_alert() {
    let error = Mapper::observation(&alert(&[]), "app.sample").unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
}

// iOS 26.2 Home: icons are buttons whose identifier is their name.
#[test]
fn the_home_screen_is_not_an_alert() {
    let tree = alert(&[
        ("AXButton", "Mapas", Some("Mapas")),
        ("AXButton", "Ajustes", Some("Ajustes")),
        ("AXSlider", "Buscar", Some("spotlight-pill")),
    ]);
    let error = Mapper::observation(&tree, "app.sample").unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
    // Reading SpringBoard itself is reading the Home screen, never an alert.
    let home = Mapper::observation(&tree, SPRING_BOARD).unwrap();
    assert!(home.nodes.iter().all(|node| node.system_owner.is_none()));
    assert_eq!(home.nodes.len(), 4);
}

#[test]
fn the_tree_of_the_app_that_just_left_the_front_is_refused() {
    let tree = tree(
        vec![node(0, None, "AXApplication", Some("Previous")), node(1, Some(0), "AXButton", Some("Pay"))],
        10,
        None,
    )
    .attributed_with(|_| Some("com.example.previous".to_owned()), |_| false);
    let error = Mapper::observation(&tree, "com.example.requested").unwrap_err();
    assert_eq!(error.code, TrailErrorCode::ApplicationNotForeground);
    assert!(error.retryable);
    let previous = Mapper::observation(&tree, "com.example.previous").unwrap();
    assert_eq!(labels(&previous), [Some("Previous"), Some("Pay")]);
}

#[test]
fn a_system_view_service_in_front_is_read_as_the_app_it_draws_in() {
    let tree = tree(
        vec![node(0, None, "AXApplication", Some("Service")), node(1, Some(0), "AXButton", Some("Done"))],
        10,
        None,
    )
    .attributed_with(|_| Some("com.example.viewservice".to_owned()), |_| true);
    let observation = Mapper::observation(&tree, "com.example.requested").unwrap();
    assert_eq!(labels(&observation), [Some("Service"), Some("Done")]);
}

#[test]
fn only_an_app_bundle_tagged_hidden_is_a_view_service() {
    let cases: [(&[&str], bool); 3] = [(&["hidden"], true), (&["watch-companion"], false), (&[], false)];
    for (tags, expected) in cases {
        let tags = tags.iter().map(|tag| plist::Value::String((*tag).to_owned())).collect();
        let mut info = plist::Dictionary::new();
        info.insert("SBAppTags".to_owned(), plist::Value::Array(tags));
        assert_eq!(Identity::is_view_service_info(&info), expected);
    }
}

#[test]
fn a_scroll_area_says_it_scrolls_never_whether_it_can_move_further() {
    let tree = tree(
        vec![
            node(0, None, "AXApplication", Some("Sample")),
            node(1, Some(0), "AXScrollArea", Some("Flights")),
            node(2, Some(1), "AXButton", Some("Row")),
        ],
        10,
        None,
    );
    let observation = Mapper::observation(&tree, "app.sample").unwrap();
    assert_eq!(observation.nodes[1].role, PerceptionRole::ScrollView);
    assert_eq!(observation.nodes[1].scrollable, Some(true));
    assert_eq!(observation.nodes[1].can_scroll_forward, None);
    assert_eq!(observation.nodes[1].can_scroll_backward, None);
    assert_eq!(observation.nodes[2].scrollable, None);
}

#[test]
fn a_cut_tree_says_why() {
    let mut tree = tree(vec![node(0, None, "AXApplication", Some("Sample"))], 10, None);
    tree.truncation_reason = Some("probe_limit".to_owned());
    let observation = Mapper::observation(&tree, "app.sample").unwrap();
    assert!(observation.truncated);
    assert_eq!(observation.truncation_reason.as_deref(), Some("probe_limit"));
}

// A WKWebView's elements live in WebKit's WebContent process, which runs no app.
#[test]
fn web_content_of_the_apps_own_web_view_is_the_apps_though_another_process_vends_it() {
    const APP: &str = "com.example.SampleApp";
    let tree = tree(
        vec![
            node(0, None, "AXApplication", Some("Example App")),
            node(1, Some(0), "AXHeading", Some("Payment")),
            node(2, Some(0), "AXWebArea", None),
            node(3, Some(2), "AXButton", Some("Copy payment code")).pid(42),
            node(4, Some(2), "AXStaticText", Some("Total amount")).pid(42),
            node(5, Some(0), "AXGroup", Some("Status bar")).pid(7),
            node(6, Some(5), "AXStaticText", Some("9:41")).pid(7),
        ],
        10,
        None,
    )
    .attributed_with(
        |pid| match pid {
            10 => Some(APP.to_owned()),
            7 => Some(SPRING_BOARD.to_owned()),
            _ => None,
        },
        |_| false,
    );
    assert_eq!(tree.root_bundle_identifier.as_deref(), Some(APP));
    assert_eq!(
        tree.nodes.iter().map(|node| node.application_id.as_deref()).collect::<Vec<_>>(),
        [Some(APP), Some(APP), Some(APP), None, None, Some(SPRING_BOARD), Some(SPRING_BOARD)]
    );
    let observation = Mapper::observation(&tree, APP).unwrap();
    assert_eq!(
        labels(&observation),
        [Some("Example App"), Some("Payment"), None, Some("Copy payment code"), Some("Total amount")]
    );
    assert_eq!(
        observation.nodes.iter().map(|node| node.parent_index).collect::<Vec<_>>(),
        [None, Some(0), Some(0), Some(2), Some(2)]
    );
    assert_eq!(observation.nodes[3].role, PerceptionRole::Button);
}

#[test]
fn only_an_apps_main_binary_names_an_application() {
    let bundle = Identity::application_bundle_path;
    assert_eq!(
        bundle("/Users/dev/Devices/D/data/Containers/Bundle/Application/A/ExampleApp.app/ExampleApp").as_deref(),
        Some("/Users/dev/Devices/D/data/Containers/Bundle/Application/A/ExampleApp.app")
    );
    assert_eq!(
        bundle("/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app/SpringBoard").as_deref(),
        Some("/R/RuntimeRoot/System/Library/CoreServices/SpringBoard.app")
    );
    let web = "System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/com.apple.WebKit.WebContent";
    assert_eq!(bundle(&format!("/R/RuntimeRoot/{web}")), None);
    assert_eq!(bundle(&format!("/Applications/Xcode.app/Contents/Developer/Platforms/RuntimeRoot/{web}")), None);
}
