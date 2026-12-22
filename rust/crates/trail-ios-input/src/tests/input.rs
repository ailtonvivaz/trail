use std::collections::HashSet;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use trail_base::{TrailErrorCode, TrailResult};
use trail_ios_toolchain::native::BOOTED_STATE;
use trail_ios_toolchain::{IosSimulatorGuestService, IosSimulatorGuestServices, IosSimulatorVersion};
use trail_runtime::{
    DevicePosture, InputKey, InputKeyModifier, InputResolutionMethod, InteractivePointerContact,
    InteractivePointerEvent, InteractivePointerPhase, NormalizedPoint, PhysicalInputAction, ScreenDisplay,
    ScreenGeometry, ScreenPixelSize,
};

use super::{geometry, point, rect};
use crate::dtuhid_transport::IosSimulatorDtuhidTransport;
use crate::indigo_session::client_needs_recreation;
use crate::indigo_transport::{IosSimulatorIndigoTransport, digitizer_target};
use crate::input_plan::{
    DigitizerPoint, IosSimulatorInputPlan as Plan, IosSimulatorKeyModifier as Modifier, IosSimulatorKeystroke as Stroke,
};
use crate::input_transport::{
    IosSimulatorInputTransport, IosSimulatorInputTransportFactory, IosSimulatorInputTransportKind as Kind,
    IosSimulatorInputTransportReason as Reason, IosSimulatorInputTransportSelection,
    IosSimulatorInputTransportSelector as Selector,
};
use crate::{IosSimulatorGuestNotifier, IosSimulatorNotificationPosting, IosSystemNavigationStyle};

fn selector(forced: Option<&str>, dtuhidd: bool, version: Option<&'static str>) -> Selector {
    Selector {
        environment: forced
            .map(|value| (Selector::OVERRIDE_ENVIRONMENT_KEY.to_owned(), value.to_owned()))
            .into_iter()
            .collect(),
        services: IosSimulatorGuestServices {
            file_exists: Arc::new(move |path| {
                path == IosSimulatorGuestServices::path_of(IosSimulatorGuestService::Digitizer) && dtuhidd
            }),
            read_property_list: Arc::new(move |path| {
                if path != std::path::Path::new(IosSimulatorGuestServices::CORE_SIMULATOR_INFO_PATH) {
                    return None;
                }
                let mut info = plist::Dictionary::new();
                info.insert("CFBundleShortVersionString".to_owned(), plist::Value::String(version?.to_owned()));
                Some(info)
            }),
        },
    }
}

#[test]
fn an_xcode_27_host_drives_dtuhidd() {
    let selection = selector(None, true, Some("1174.20")).select();
    assert_eq!(selection.kind, Kind::Dtuhid);
    assert_eq!(selection.reason, Reason::DtuhiddPresent);
    assert_eq!(selection.core_simulator_version.as_deref(), Some("1174.20"));
}

#[test]
fn an_xcode_26_host_has_no_dtuhidd_at_all_and_drives_indigo() {
    let selection = selector(None, false, Some("1051.17.7")).select();
    assert_eq!(selection.kind, Kind::Indigo);
    assert_eq!(selection.reason, Reason::DtuhiddMissing);
    assert_eq!(selection.core_simulator_version.as_deref(), Some("1051.17.7"));
}

#[test]
fn dtuhidd_on_disk_under_an_older_core_simulator_still_drives_indigo() {
    let selection = selector(None, true, Some("1051.17.7")).select();
    assert_eq!(selection.kind, Kind::Indigo);
    assert_eq!(selection.reason, Reason::CoreSimulatorTooOld);
    // An unreadable CoreSimulator version is the same answer: take the older transport.
    let unreadable = selector(None, true, None).select();
    assert_eq!(unreadable.kind, Kind::Indigo);
    assert_eq!(unreadable.reason, Reason::CoreSimulatorTooOld);
}

#[test]
fn the_gate_sits_between_the_measured_versions() {
    let minimum = Selector::MINIMUM_CORE_SIMULATOR_VERSION;
    assert!(IosSimulatorVersion::parse("1051.17.7").unwrap() < minimum);
    assert!(IosSimulatorVersion::parse("1174.20").unwrap() >= minimum);
}

#[test]
fn the_override_forces_either_transport_whatever_the_host_looks_like() {
    let indigo = selector(Some("indigo"), true, Some("1174.20")).select();
    assert_eq!((indigo.kind, indigo.reason), (Kind::Indigo, Reason::Overridden));
    let dtuhid = selector(Some("DTUHID"), false, Some("1051.17.7")).select();
    assert_eq!((dtuhid.kind, dtuhid.reason), (Kind::Dtuhid, Reason::Overridden));
}

#[test]
fn a_name_that_is_not_a_transport_is_ignored_not_guessed_at() {
    let selection = selector(Some("magic"), true, Some("1174.20")).select();
    assert_eq!((selection.kind, selection.reason), (Kind::Dtuhid, Reason::DtuhiddPresent));
}

#[test]
fn the_factory_builds_the_transport_the_selection_names() {
    for kind in [Kind::Indigo, Kind::Dtuhid] {
        let selection =
            IosSimulatorInputTransportSelection { kind, reason: Reason::Overridden, core_simulator_version: None };
        assert_eq!(IosSimulatorInputTransportFactory::make_selected("UDID", &selection).kind(), kind);
    }
}

#[tokio::test]
async fn indigo_refuses_iphone_duo_by_name() {
    let error = IosSimulatorIndigoTransport::new("UDID").prepare(true).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InputUnsupported);
    assert!(error.message.contains("iPhone Duo"));
    assert!(error.message.contains("Xcode 27"));
}

#[tokio::test]
async fn indigo_refuses_a_multi_finger_gesture_and_a_finger_entering_before_any_write() {
    let transport = IosSimulatorIndigoTransport::new("UDID");
    let together =
        InteractivePointerEvent::together("g", 1, InteractivePointerPhase::Began, &[point(0.4, 0.5), point(0.6, 0.5)])
            .unwrap();
    let entering = InteractivePointerEvent::new(
        "g",
        2,
        vec![
            InteractivePointerContact::new(0, InteractivePointerPhase::Moved, point(0.4, 0.5)).unwrap(),
            InteractivePointerContact::new(1, InteractivePointerPhase::Began, point(0.6, 0.5)).unwrap(),
        ],
    )
    .unwrap();
    for event in [together, entering] {
        let error = transport.perform_interactive_pointer(&event, None, false).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InputUnsupported);
    }
}

#[test]
fn text_becomes_the_same_us_keyboard_usages_for_either_transport() {
    assert_eq!(
        Plan::keyboard_plan("aA1 !").unwrap(),
        [
            Stroke::shifted(0x04, false),
            Stroke::shifted(0x04, true),
            Stroke::shifted(0x1E, false),
            Stroke::shifted(0x2C, false),
            Stroke::shifted(0x1E, true),
        ]
    );
}

#[test]
fn a_line_break_in_text_inserts_one_newline_without_submitting_the_field() {
    for separator in ["\n", "\r", "\r\n"] {
        assert_eq!(
            Plan::keyboard_plan(&format!("a{separator}b")).unwrap(),
            [Stroke::plain(0x04), Stroke::new(0x28, vec![Modifier::Option]), Stroke::plain(0x05)]
        );
    }
}

#[test]
fn text_the_us_keyboard_cannot_represent_is_refused_typed() {
    for text in ["🚀", "a–b", "10€", "“ok”", "ñ̃"] {
        assert!(Plan::keyboard_plan(text).is_err(), "{text}");
    }
}

#[test]
fn the_refusal_names_the_character_where_it_is_and_the_strategy_that_types_it() {
    let error = Plan::keyboard_plan("Olá 👍🏽 ok").unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InputUnsupported);
    // One character: the emoji with its skin tone is never split.
    assert_eq!(error.detail_value("unsupportedCharacter"), Some("👍🏽"));
    assert_eq!(error.detail_value("characterOffset"), Some("4"));
    assert_eq!(error.detail_value("reason"), Some("untypeable_character"));
    assert!(!error.message.contains("xcuitest"));
}

#[test]
fn accented_latin_letters_are_typed_with_the_us_dead_keys() {
    let option = Modifier::Option;
    let dead = |usage| Stroke::new(usage, vec![option]);
    // ç = ⌥C; ã = ⌥N, A; é = ⌥E, E; Ê = ⌥I, ⇧E; ü = ⌥U, U; à = ⌥`, A
    assert_eq!(
        Plan::keyboard_plan("çãéÊüà").unwrap(),
        [
            dead(0x06),
            dead(0x11),
            Stroke::shifted(0x04, false),
            dead(0x08),
            Stroke::shifted(0x08, false),
            dead(0x0C),
            Stroke::shifted(0x08, true),
            dead(0x18),
            Stroke::shifted(0x18, false),
            dead(0x35),
            Stroke::shifted(0x04, false),
        ]
    );
    assert_eq!(Plan::keyboard_plan("Ç").unwrap(), [Stroke::new(0x06, vec![option, Modifier::Shift])]);
}

#[test]
fn a_decomposed_accent_is_the_same_letter_as_the_precomposed_one() {
    assert_eq!(Plan::keyboard_plan("e\u{0301}").unwrap(), Plan::keyboard_plan("é").unwrap());
}

#[test]
fn keys_and_buttons_resolve_to_nothing_points_resolve_to_themselves() {
    let geometry = geometry(393.0, 852.0);
    let key = PhysicalInputAction::PressKey { key: InputKey::Return, modifiers: HashSet::new() };
    assert!(Plan::resolution(&PhysicalInputAction::Home, &geometry).is_none());
    assert!(Plan::resolution(&key, &geometry).is_none());
    let tapped = point(0.25, 0.75);
    let tap = Plan::resolution(&PhysicalInputAction::Tap { point: tapped }, &geometry).unwrap();
    assert_eq!(tap.point, Some(tapped));
    assert_eq!(tap.method, InputResolutionMethod::ExplicitPoint);
}

#[test]
fn a_key_with_modifiers_is_one_keystroke_with_the_modifiers_held_around_it() {
    use InputKeyModifier as Held;
    assert_eq!(Plan::keystroke(InputKey::Return, &HashSet::new()), Stroke::plain(0x28));
    assert_eq!(
        Plan::keystroke(InputKey::Return, &HashSet::from([Held::Shift])),
        Stroke::new(0x28, vec![Modifier::Shift])
    );
    assert_eq!(
        Plan::keystroke(InputKey::ArrowLeft, &HashSet::from([Held::Command, Held::Option, Held::Control, Held::Shift])),
        Stroke::new(0x50, vec![Modifier::Shift, Modifier::Control, Modifier::Option, Modifier::Command])
    );
    assert_eq!(Modifier::Control as u32, 0xE0);
    assert_eq!(Modifier::Command as u32, 0xE3);
}

#[test]
fn a_button_carries_no_contact_point() {
    let origin = DigitizerPoint { x: 0.0, y: 0.0 };
    assert_eq!(Plan::resolved_points(&PhysicalInputAction::Home, &geometry(393.0, 852.0)), (origin, origin));
}

#[test]
fn indigo_discards_its_client_when_the_device_state_reads_other_than_booted() {
    assert!(!client_needs_recreation(Some(BOOTED_STATE)));
    assert!(client_needs_recreation(Some(BOOTED_STATE - 1)));
    assert!(client_needs_recreation(Some(BOOTED_STATE + 1)));
    assert!(!client_needs_recreation(None));
}

#[test]
fn dtuhid_rebuilds_a_stale_reused_connection_once_never_a_fresh_one() {
    let not_ready = trail_base::TrailError::new(TrailErrorCode::DeviceNotReady, "stale").retryable(true);
    let other = trail_base::TrailError::new(TrailErrorCode::InvalidArgument, "x");
    assert!(IosSimulatorDtuhidTransport::should_reconnect(true, false, &not_ready));
    assert!(!IosSimulatorDtuhidTransport::should_reconnect(false, false, &not_ready));
    assert!(!IosSimulatorDtuhidTransport::should_reconnect(true, true, &not_ready));
    assert!(!IosSimulatorDtuhidTransport::should_reconnect(true, false, &other));
}

fn portrait_seed() -> ScreenGeometry {
    let size = ScreenPixelSize::new(2064, 2752).unwrap();
    ScreenGeometry::new(rect(0.0, 0.0, 1032.0, 1376.0), Some(size), 2.0, None, None, None).unwrap()
}

/// The seed as the host reports it after `turns` quarter turns of the interface.
fn turned(turns: i64) -> ScreenGeometry {
    let native = ScreenPixelSize::new(2064, 2752).unwrap();
    let (width, height) = if turns % 2 == 1 { (1376.0, 1032.0) } else { (1032.0, 1376.0) };
    let size = ScreenPixelSize::new((width * 2.0) as i64, (height * 2.0) as i64).unwrap();
    let display = ScreenDisplay::new(1, 1, None, native, turns).unwrap();
    ScreenGeometry::new(rect(0.0, 0.0, width, height), Some(size), 2.0, None, Some(display), None).unwrap()
}

#[test]
fn a_gesture_and_a_finite_tap_land_on_the_same_digitizer_point() {
    for turns in 0..=3 {
        let geometry = turned(turns);
        let display = Plan::interactive_pointer_display(None, Some(&geometry), Some(&portrait_seed()));
        for point in [point(0.9, 0.1), point(0.25, 0.7)] {
            let gesture = Plan::digitizer_point(point, display.as_ref());
            let tap = Plan::resolved_points(&PhysicalInputAction::Tap { point }, &geometry).0;
            assert_eq!(gesture, tap);
        }
    }
}

#[test]
fn landscape_maps_the_upright_point_to_the_native_digitizer() {
    let display = Plan::interactive_pointer_display(None, Some(&turned(1)), Some(&portrait_seed()));
    let mapped = Plan::digitizer_point(NormalizedPoint::new(0.9, 0.1).unwrap(), display.as_ref());
    assert_eq!(display.unwrap().content_rotation, 1);
    assert!((mapped.x - 0.1).abs() < 1e-9);
    assert!((mapped.y - 0.1).abs() < 1e-9);
}

#[test]
fn without_a_live_stream_the_hosts_witness_of_the_turn_stands() {
    let display = Plan::interactive_pointer_display(None, None, Some(&turned(3)));
    assert_eq!(display.unwrap().content_rotation, 3);
}

#[test]
fn a_multi_panel_device_keeps_the_lit_panel_it_resolved() {
    let native = ScreenPixelSize::new(2064, 2752).unwrap();
    let lit = ScreenDisplay::new(2, 2, Some(DevicePosture::Unfolded), native, 2).unwrap();
    let display = Plan::interactive_pointer_display(Some(lit), Some(&turned(1)), Some(&portrait_seed()));
    assert_eq!(display, Some(lit));
    assert_eq!(digitizer_target(display.as_ref()), 0x4000_0002);
    assert_eq!(digitizer_target(turned(1).display.as_ref()), 0x32);
}

#[test]
fn navigation_follows_the_screens_shape() {
    use IosSystemNavigationStyle::{EdgeGesture, HomeButton};
    assert_eq!(IosSystemNavigationStyle::resolve(None, &geometry(393.0, 852.0)), EdgeGesture);
    assert_eq!(IosSystemNavigationStyle::resolve(None, &geometry(375.0, 667.0)), HomeButton);
}

struct Posted(Mutex<Vec<String>>);

#[async_trait]
impl IosSimulatorNotificationPosting for Posted {
    async fn post(&self, name: &str) -> TrailResult<()> {
        self.0.lock().unwrap().push(name.to_owned());
        Ok(())
    }
}

#[tokio::test]
async fn a_guest_notification_is_posted_in_process() {
    let posted = Arc::new(Posted(Mutex::new(Vec::new())));
    let notifier = IosSimulatorGuestNotifier::new("SIM-UDID", Some(posted.clone()));

    notifier.post(IosSimulatorGuestNotifier::SHAKE).await.unwrap();

    assert_eq!(*posted.0.lock().unwrap(), ["com.apple.UIKit.SimulatorShake"]);
}

// Measured live (SpringBoard hit location): upright (u, v) lands at native (v, 1 - u) on the
// unfolded inner panel, whose content rotation is 1.
#[test]
fn touch_points_are_panel_native_the_landscape_inner_panel_turns_the_cover_does_not() {
    let panel = |identifier, posture, width, height, rotation| {
        let native = ScreenPixelSize::new(width, height).unwrap();
        ScreenDisplay::new(identifier, 2, Some(posture), native, rotation).unwrap()
    };
    let screen = |width, height, pixels: (i64, i64), display| {
        let size = ScreenPixelSize::new(pixels.0, pixels.1).unwrap();
        ScreenGeometry::new(rect(0.0, 0.0, width, height), Some(size), 3.0, None, Some(display), None).unwrap()
    };
    let unfolded = screen(2852.0 / 3.0, 2006.0 / 3.0, (2852, 2006), panel(3, DevicePosture::Unfolded, 2006, 2852, 1));
    let turned = Plan::native_digitizer_point(point(0.3935, 0.904), &unfolded);
    assert!((turned.x - 0.904).abs() < 1e-9);
    assert!((turned.y - 0.6065).abs() < 1e-9);

    let cover = screen(466.0, 678.0, (1398, 2034), panel(1, DevicePosture::Folded, 1398, 2034, 0));
    let kept = Plan::native_digitizer_point(point(0.25, 0.75), &cover);
    assert_eq!((kept.x, kept.y), (0.25, 0.75));
}
