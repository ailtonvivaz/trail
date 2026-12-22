//! Envelope, display report and motion decoding.

use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail};
use trail_runtime::{DevicePhysicalOrientation, ScreenPixelSize, ScreenRect};
use uuid::Uuid;

use super::fixtures::*;
use crate::native::{XpcObject, XpcType};
use crate::*;

const UDID: &str = "00008150-001A2B3C4D5E6F70";

fn request_fields(object: XpcObject) -> IosXpcDictionary {
    IosXpcDictionary::new(object, "request").unwrap()
}

#[test]
fn a_request_carries_the_ddi_envelope_with_the_version_split_into_components() {
    let version = IosCoreDeviceVersion::parse("651.13.4").unwrap();
    let invocation = Uuid::new_v4();
    let fields =
        request_fields(IosCoreDeviceWire::request(IosCoreDeviceDisplayInfo::ACTION, UDID, &version, None, invocation));

    assert_eq!(fields.string("CoreDevice.actionIdentifier").unwrap(), "com.apple.coredevice.action.displayinfo");
    assert_eq!(fields.string("CoreDevice.deviceIdentifier").unwrap(), UDID);
    assert_eq!(
        fields.string("CoreDevice.invocationIdentifier").unwrap(),
        invocation.hyphenated().to_string().to_uppercase()
    );
    assert_eq!(fields.value("CoreDevice.CoreDeviceDDIProtocolVersion").unwrap().as_int64(), Some(1));
    let version = fields.dictionary("CoreDevice.coreDeviceVersion").unwrap();
    assert_eq!(version.string("stringValue").unwrap(), "651.13.4");
    assert_eq!(version.integer("originalComponentsCount").unwrap(), 3);
    let components: Vec<_> = version.array("components").unwrap().iter().map(XpcObject::as_uint64).collect();
    assert_eq!(components, [Some(651), Some(13), Some(4)]);
    assert_eq!(fields.dictionary("CoreDevice.input").unwrap().object.entry_count(), 0);
}

#[test]
fn a_version_with_a_non_numeric_component_is_refused() {
    for version in ["651.x", "", "651..4"] {
        assert!(IosCoreDeviceVersion::parse(version).is_err(), "{version}");
    }
}

#[test]
fn a_stream_input_carries_the_action_input_and_the_side_channel_as_an_xpc_uuid() {
    let channel = Uuid::new_v4();
    let input = IosXpcDictionary::new(IosCoreDeviceWire::stream_input(channel, None), "input").unwrap();
    let raw = input.dictionary("streamProxy").unwrap().value("sideChannel").unwrap();
    assert_eq!(raw.kind(), XpcType::Uuid);
    assert_eq!(raw.as_uuid(), Some(*channel.as_bytes()));
    assert_eq!(input.value("actualInput").unwrap().kind(), XpcType::Dictionary);
}

#[test]
fn a_provider_error_wins_over_output_and_names_domain_and_code() {
    let error = dictionary([("domain", text("com.apple.dt.CoreDeviceError")), ("code", int(1000))]);
    let reply = dictionary([("CoreDevice.error", error), ("CoreDevice.output", dictionary([]))]);

    let thrown = IosCoreDeviceWire::output(&reply, "a").unwrap_err();
    assert_eq!(thrown.code, TrailErrorCode::DeviceNotReady);
    assert!(thrown.details.contains(&TrailErrorDetail::new("domain", "com.apple.dt.CoreDeviceError")));
    assert!(thrown.details.contains(&TrailErrorDetail::new("code", "1000")));
}

#[test]
fn a_reply_without_output_is_a_protocol_mismatch_naming_the_field() {
    let thrown = IosCoreDeviceWire::output(&dictionary([]), "a").unwrap_err();
    assert_eq!(thrown.code, TrailErrorCode::ProtocolMismatch);
    assert!(thrown.details.contains(&TrailErrorDetail::new("field", "reply.CoreDevice.output")));
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum Defect {
    NotCurrent,
    DuplicateIdentity,
    EmptyIdentity,
    PartialActivity,
    UnknownBacklight,
    UnknownRotation,
    ZeroScale,
    NegativeBounds,
    NonFiniteBounds,
    TwoTypes,
    ActiveWithEmptyBounds,
    ActivityNotBoolean,
}

fn duo_screen_map() -> IosCoreDeviceScreenMap {
    IosCoreDeviceScreenMap::new([("LCD", 1), ("TVOut", 2), ("LCD-1", 3), ("Wireless", 4), ("Resizable", 5)], [])
}

/// The live Duo report (closed, cover active), trimmed to the fields Trail reads.
struct Duo {
    display_id: bool,
    activity: bool,
    backlight: fn(&str) -> &'static str,
    defect: Option<Defect>,
}

impl Default for Duo {
    fn default() -> Self {
        Self {
            display_id: true,
            activity: true,
            backlight: |name| if name == "LCD" || name == "LCD-1" { "activeOn" } else { "off" },
            defect: None,
        }
    }
}

impl Duo {
    fn reply(&self) -> XpcObject {
        let specs: [(&str, u64, &str, bool, &str); 5] = [
            ("LCD", 1, "integrated", true, "rot0"),
            ("TVOut", 2, "tvOut", false, "rot0"),
            ("LCD-1", 3, "integrated", false, "rot90"),
            ("Wireless", 4, "carPlay", false, "rot0"),
            ("Resizable", 5, "scene", false, "rot0"),
        ];
        let displays = specs.iter().enumerate().map(|(index, (name, id, kind, active, rotation))| {
            let mut fields = crate::native::XpcDictionary::new();
            fields
                .set("uniqueId", text(&format!("UID-{name}")))
                .set("name", text(name))
                .set("primary", boolean(index == 0))
                .set("pointScale", int(3))
                .set("currentOrientation", text(rotation))
                .set("type", XpcObject::dictionary([(*kind, dictionary([]))]))
                .set("bounds", rect(0.0, 0.0, 1398.0, 2034.0))
                .set("backlightState", text((self.backlight)(name)));
            if self.display_id {
                fields.set("displayId", XpcObject::uint64(*id));
            }
            // A partially reported activity leaves the first display without it.
            if self.activity && !(index == 0 && self.defect == Some(Defect::PartialActivity)) {
                fields.set("active", boolean(*active));
            }
            if index == 0 {
                match self.defect {
                    Some(Defect::DuplicateIdentity) => fields.set("uniqueId", text("UID-TVOut")),
                    Some(Defect::EmptyIdentity) => fields.set("uniqueId", text("")),
                    Some(Defect::UnknownBacklight) => fields.set("backlightState", text("glowing")),
                    Some(Defect::UnknownRotation) => fields.set("currentOrientation", text("rot45")),
                    Some(Defect::ZeroScale) => fields.set("pointScale", int(0)),
                    Some(Defect::NegativeBounds) => fields.set("bounds", rect(0.0, 0.0, -1.0, 2034.0)),
                    Some(Defect::NonFiniteBounds) => fields.set("bounds", rect(0.0, f64::NAN, 1398.0, 2034.0)),
                    Some(Defect::TwoTypes) => {
                        fields.set("type", dictionary([("integrated", dictionary([])), ("tvOut", dictionary([]))]))
                    }
                    Some(Defect::ActiveWithEmptyBounds) => fields.set("bounds", rect(0.0, 0.0, 0.0, 0.0)),
                    Some(Defect::ActivityNotBoolean) => fields.set("active", text("yes")),
                    Some(Defect::NotCurrent | Defect::PartialActivity) | None => &mut fields,
                };
            }
            fields.build()
        });
        let output =
            dictionary([("current", boolean(self.defect != Some(Defect::NotCurrent))), ("displays", array(displays))]);
        dictionary([("CoreDevice.output", output)])
    }
}

fn report(duo: Duo, map: Option<&IosCoreDeviceScreenMap>) -> Result<IosCoreDeviceDisplayReport, TrailError> {
    IosCoreDeviceDisplayInfo::report_from_reply(&duo.reply(), map)
}

#[test]
fn the_duo_report_decodes_with_screen_ids_from_display_id() {
    let report = report(Duo::default(), Some(&duo_screen_map())).unwrap();

    assert_eq!(report.displays.len(), 5);
    let cover = report.display(1).unwrap();
    assert_eq!(cover.name, "LCD");
    assert_eq!(cover.is_active, Some(true));
    assert_eq!(cover.backlight, Some(IosCoreDeviceBacklight::ActiveOn));
    assert!(cover.is_primary && cover.is_integrated);
    assert_eq!(cover.bounds, ScreenRect::new(0.0, 0.0, 1398.0, 2034.0).unwrap());
    assert_eq!(cover.point_scale, 3);
    let inner = report.display(3).unwrap();
    assert_eq!(inner.name, "LCD-1");
    assert_eq!(inner.rotation, IosCoreDeviceDisplayRotation::Rot90);
    assert_eq!(report.integrated().map(|display| display.name.as_str()).collect::<Vec<_>>(), ["LCD", "LCD-1"]);
    assert_eq!(report.layout(), IosCoreDeviceDisplayLayout::Activity { active: vec![cover.clone()] });
}

#[test]
fn without_display_id_the_display_list_supplies_the_screen_id() {
    let mapped = report(Duo { display_id: false, ..Duo::default() }, Some(&duo_screen_map())).unwrap();
    assert_eq!(mapped.display(3).unwrap().name, "LCD-1");
    let unmapped = report(Duo { display_id: false, ..Duo::default() }, None).unwrap();
    assert!(unmapped.displays.iter().all(|display| display.screen_id.is_none()));
}

#[test]
fn a_display_id_that_contradicts_the_display_list_is_refused() {
    let map = IosCoreDeviceScreenMap::new([("LCD", 3), ("LCD-1", 1)], []);
    let thrown = report(Duo::default(), Some(&map)).unwrap_err();
    assert_eq!(thrown.code, TrailErrorCode::ProtocolMismatch);
}

fn display(id: i64, name: &str, kind: &str, shape: Option<(i64, i64, i64, Option<i64>)>) -> plist::Value {
    let mut fields = plist::Dictionary::new();
    fields.insert("screenID".into(), id.into());
    fields.insert("displayName".into(), name.into());
    fields.insert("displayType".into(), kind.into());
    if let Some((width, height, scale, rotation)) = shape {
        fields.insert("width".into(), width.into());
        fields.insert("height".into(), height.into());
        fields.insert("scale".into(), scale.into());
        if let Some(rotation) = rotation {
            fields.insert("nativeRotation".into(), rotation.into());
        }
    }
    plist::Value::Dictionary(fields)
}

fn capabilities(displays: Option<Vec<plist::Value>>) -> plist::Value {
    let mut inner = plist::Dictionary::new();
    if let Some(displays) = displays {
        inner.insert("displays".into(), plist::Value::Array(displays));
    }
    let mut root = plist::Dictionary::new();
    root.insert("capabilities".into(), plist::Value::Dictionary(inner));
    plist::Value::Dictionary(root)
}

#[test]
fn the_display_list_is_read_from_the_device_type_capabilities() {
    let shapeless = capabilities(Some(vec![
        display(1, "LCD", "integrated", None),
        display(3, "LCD-1", "integrated", None),
        display(2, "TVOut", "tvOut", None),
    ]));
    let map = IosCoreDeviceScreenMap::from_capabilities(Some(&shapeless)).unwrap();
    assert_eq!(
        map.screen_ids_by_name,
        [("LCD".to_owned(), 1), ("LCD-1".to_owned(), 3), ("TVOut".to_owned(), 2)].into()
    );
    assert!(map.integrated_panels.is_empty());

    // Measured iPhone Duo capabilities.plist panel shapes (Xcode 27.2).
    let duo = capabilities(Some(vec![
        display(1, "LCD", "integrated", Some((1398, 2034, 3, Some(0)))),
        display(3, "LCD-1", "integrated", Some((2007, 2853, 3, Some(270)))),
        display(2, "TVOut", "tvOut", Some((720, 480, 1, None))),
    ]));
    let panels = IosCoreDeviceScreenMap::from_capabilities(Some(&duo)).unwrap().integrated_panels;
    assert_eq!(panels.keys().copied().collect::<Vec<_>>(), [1, 3]);
    assert_eq!(panels[&1].native_pixel_size, ScreenPixelSize::new(1398, 2034).unwrap());
    assert_eq!(panels[&1].native_quarter_turns, 0);
    assert_eq!(panels[&3].native_quarter_turns, 1);
    assert_eq!(panels[&3].scale, 3.0);
    assert!(IosCoreDeviceScreenMap::from_capabilities(Some(&capabilities(None))).is_err());
}

#[test]
fn malformed_reports_are_refused() {
    use Defect::*;
    for defect in [
        NotCurrent,
        DuplicateIdentity,
        EmptyIdentity,
        PartialActivity,
        UnknownBacklight,
        UnknownRotation,
        ZeroScale,
        NegativeBounds,
        NonFiniteBounds,
        TwoTypes,
        ActiveWithEmptyBounds,
        ActivityNotBoolean,
    ] {
        let thrown = report(Duo { defect: Some(defect), ..Duo::default() }, Some(&duo_screen_map()))
            .expect_err(&format!("{defect:?}"));
        assert_eq!(thrown.code, TrailErrorCode::ProtocolMismatch, "{defect:?}");
    }
}

#[test]
fn no_activity_evidence_is_legacy_and_backlight_alone_names_the_active_panel() {
    let legacy = report(Duo { activity: false, backlight: |_| "unknown", ..Duo::default() }, Some(&duo_screen_map()));
    assert_eq!(legacy.unwrap().layout(), IosCoreDeviceDisplayLayout::Legacy);

    let backlight: fn(&str) -> &'static str = |name| if name == "LCD-1" { "activeOn" } else { "off" };
    let lit = report(Duo { activity: false, backlight, ..Duo::default() }, Some(&duo_screen_map())).unwrap();
    assert_eq!(lit.layout(), IosCoreDeviceDisplayLayout::Activity { active: vec![lit.display(3).unwrap().clone()] });
}

#[test]
fn a_pushed_display_event_yields_its_reports_and_another_side_channel_is_refused() {
    let channel = Uuid::new_v4();
    let output = Duo::default().reply().get("CoreDevice.output").unwrap();
    let event = pushed(channel, vec![output.clone(), output]);

    let elements = IosCoreDeviceWire::pushed_elements(&event, channel).unwrap();
    assert_eq!(elements.len(), 2);
    let report = IosCoreDeviceDisplayInfo::report(
        &IosXpcDictionary::new(elements[0].clone(), "e").unwrap(),
        Some(&duo_screen_map()),
    )
    .unwrap();
    assert_eq!(report.display(1).unwrap().is_active, Some(true));
    assert!(IosCoreDeviceWire::pushed_elements(&event, Uuid::new_v4()).is_err());
}

#[test]
fn motion_capabilities_default_an_unmentioned_capability_to_unsupported() {
    let reply = dictionary([("CoreDevice.output", dictionary([("hingeAngle", boolean(true))]))]);
    assert_eq!(
        IosCoreDeviceMotion::capabilities(&reply).unwrap(),
        IosCoreDeviceMotionCapabilities { hinge_angle: true, device_motion_state: false }
    );
}

#[test]
fn the_hinge_stream_asks_for_a_tenth_of_a_degree_every_100_ms_in_attoseconds() {
    let input = IosXpcDictionary::new(IosCoreDeviceMotion::hinge_stream_input(Uuid::new_v4()), "input").unwrap();
    let actual = input.dictionary("actualInput").unwrap();
    let threshold = actual.dictionary("changeThreshold").unwrap();
    assert_eq!(threshold.double("value").unwrap(), 0.1);
    let unit = threshold.dictionary("unit").unwrap();
    assert_eq!(unit.string("symbol").unwrap(), "°");
    assert_eq!(unit.dictionary("converter").unwrap().double("coefficient").unwrap(), 1.0);
    let interval = actual.array("updateInterval").unwrap();
    assert_eq!(interval.len(), 2);
    assert_eq!(interval[0].as_int64(), Some(0));
    assert_eq!(interval[1].as_uint64(), Some(100_000_000_000_000_000));
}

fn hinge_sample(valid: bool, timestamp: f64, degrees: f64, symbol: &str) -> XpcObject {
    let converter = dictionary([("coefficient", double(1.0)), ("constant", double(0.0))]);
    let unit = dictionary([("symbol", text(symbol)), ("converter", converter)]);
    dictionary([
        ("isAngleValid", boolean(valid)),
        ("timestamp", double(timestamp)),
        ("angle", dictionary([("value", double(degrees)), ("unit", unit)])),
    ])
}

#[test]
fn hinge_samples_keep_valid_angles_oldest_first_and_skip_invalid_ones() {
    let channel = Uuid::new_v4();
    let event = pushed(
        channel,
        vec![
            hinge_sample(true, 12.0, 130.0, "°"),
            hinge_sample(false, 13.0, 999.0, "°"),
            hinge_sample(true, 11.0, 3.0, "°"),
        ],
    );
    assert_eq!(
        IosCoreDeviceMotion::hinge_samples(&event, channel, 20.0).unwrap(),
        [IosHingeAngleSample { degrees: 3.0, uptime: 11.0 }, IosHingeAngleSample { degrees: 130.0, uptime: 12.0 }]
    );
}

#[test]
fn a_hinge_sample_from_the_future_out_of_range_or_not_in_degrees_is_refused() {
    let channel = Uuid::new_v4();
    for sample in
        [hinge_sample(true, 30.0, 10.0, "°"), hinge_sample(true, 1.0, 181.0, "°"), hinge_sample(true, 1.0, 10.0, "rad")]
    {
        assert!(IosCoreDeviceMotion::hinge_samples(&pushed(channel, vec![sample]), channel, 20.0).is_err());
    }
}

#[test]
fn motion_state_reads_the_physical_orientation_oldest_first() {
    use DevicePhysicalOrientation::*;
    let state = |timestamp: f64, orientation: i64, non_flat: i64, locked: i64| {
        let property = |value| dictionary([("int", int(value))]);
        dictionary([
            ("timestamp", double(timestamp)),
            (
                "properties",
                dictionary([
                    ("propertyA", property(orientation)),
                    ("propertyB", property(non_flat)),
                    ("propertyC", property(locked)),
                ]),
            ),
        ])
    };
    let channel = Uuid::new_v4();
    let event = pushed(channel, vec![state(21.0, 1, 1, 0), state(20.0, 3, 2, 0), state(22.0, 5, 4, 1)]);
    let sample = |orientation, non_flat_orientation, orientation_locked, uptime| IosDeviceMotionStateSample {
        orientation,
        non_flat_orientation,
        orientation_locked,
        uptime,
    };
    assert_eq!(
        IosCoreDeviceMotion::motion_state_samples(&event, channel).unwrap(),
        [
            sample(LandscapeLeft, PortraitUpsideDown, false, 20.0),
            sample(Portrait, Portrait, false, 21.0),
            sample(FaceUp, LandscapeRight, true, 22.0),
        ]
    );
    assert_eq!(IosCoreDeviceMotion::orientation(0), Unknown);
    assert_eq!(IosCoreDeviceMotion::orientation(6), FaceDown);
}
