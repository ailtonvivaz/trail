//! The `monitormotion` feature: capability query and the `streamhingeangle` and
//! `streamdevicemotionstate` push streams. Shapes derived from idb
//! `SimulatorMotionCapability.swift`/`SimulatorHingeProtocol.swift` (MIT, Meta).

use trail_base::TrailResult;
use trail_runtime::DevicePhysicalOrientation;
use uuid::Uuid;

use crate::native::XpcObject;
use crate::protocol::IosCoreDeviceWire;
use crate::xpc_dictionary::IosXpcDictionary;

/// What the guest's motion provider advertises (`querymotioncapabilities`). A capability it does
/// not mention is not supported, the same as one it reports `false`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosCoreDeviceMotionCapabilities {
    /// Only foldable device types (iPhone Duo) report a hinge.
    pub hinge_angle: bool,
    pub device_motion_state: bool,
}

/// One hinge measurement: `0` closed … `180` flat. Device Hub's closed pose reads ≈3°, its open
/// pose ≈130° (Baguette).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosHingeAngleSample {
    pub degrees: f64,
    /// Host uptime (seconds) at which the guest measured it; the guest shares the host's Mach
    /// clock, so this is comparable with `native::system_uptime`.
    pub uptime: f64,
}

/// The device's physical orientation as the guest's motion provider reports it: what Device Hub's
/// orientation picker or a pose set, whatever the foreground app's interface does.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosDeviceMotionStateSample {
    /// Includes face up/down.
    pub orientation: DevicePhysicalOrientation,
    /// Named after `DeviceMotionStateSnapshot`'s non-flat orientation, but on iPhone Duo
    /// (Xcode 27.2) it read 2 in a landscape-left tent and lagged a pose change: not trusted.
    pub non_flat_orientation: DevicePhysicalOrientation,
    pub orientation_locked: bool,
    pub uptime: f64,
}

pub struct IosCoreDeviceMotion;

impl IosCoreDeviceMotion {
    pub const SERVICE: &'static str = "com.apple.coredevice.feature.monitormotion";
    pub const CAPABILITIES_ACTION: &'static str = "com.apple.coredevice.action.querymotioncapabilities";
    pub const HINGE_STREAM_ACTION: &'static str = "com.apple.coredevice.action.streamhingeangle";
    pub const MOTION_STATE_STREAM_ACTION: &'static str = "com.apple.coredevice.action.streamdevicemotionstate";

    pub const DEGREES_SYMBOL: &'static str = "°";
    const MAXIMUM_SAMPLES_PER_EVENT: usize = 64;
    /// Guest and host read the same clock; this only absorbs rounding in the reported double.
    const FUTURE_TOLERANCE_SECONDS: f64 = 0.05;
    const HINGE_THRESHOLD_DEGREES: f64 = 0.1;
    const UPDATE_INTERVAL_NANOSECONDS: u64 = 100_000_000;

    pub fn capabilities(reply: &XpcObject) -> TrailResult<IosCoreDeviceMotionCapabilities> {
        let output = IosCoreDeviceWire::output(reply, Self::CAPABILITIES_ACTION)?;
        Ok(IosCoreDeviceMotionCapabilities {
            hinge_angle: output.optional_boolean("hingeAngle")?.unwrap_or(false),
            device_motion_state: output.optional_boolean("deviceMotionState")?.unwrap_or(false),
        })
    }

    /// `streamhingeangle` input: push on a change of 0.1° at most every 100 ms, tagged with
    /// `side_channel`.
    pub fn hinge_stream_input(side_channel: Uuid) -> XpcObject {
        let actual_input = XpcObject::dictionary([
            ("changeThreshold", Self::measurement(Self::HINGE_THRESHOLD_DEGREES)),
            ("updateInterval", Self::duration(Self::UPDATE_INTERVAL_NANOSECONDS)),
        ]);
        IosCoreDeviceWire::stream_input(side_channel, Some(actual_input))
    }

    /// The valid samples of one pushed event, oldest first. A sample the provider marks invalid is
    /// skipped; one from the future, outside `0...180`, or in a unit other than degrees is
    /// malformed.
    pub fn hinge_samples(event: &XpcObject, side_channel: Uuid, now: f64) -> TrailResult<Vec<IosHingeAngleSample>> {
        let mut samples = Vec::new();
        for (index, element) in Self::elements(event, side_channel)?.into_iter().enumerate() {
            let sample = IosXpcDictionary::new(element, format!("event.elements[{index}]"))?;
            if !sample.boolean("isAngleValid")? {
                continue;
            }
            let uptime = sample.double("timestamp")?;
            if uptime > now + Self::FUTURE_TOLERANCE_SECONDS {
                return Err(IosXpcDictionary::malformed(&sample.field("timestamp"), "is in the future"));
            }
            let angle = sample.dictionary("angle")?;
            if angle.dictionary("unit")?.string("symbol")? != Self::DEGREES_SYMBOL {
                return Err(IosXpcDictionary::malformed(&angle.field("unit.symbol"), "is not degrees"));
            }
            let degrees = angle.double("value")?;
            if !(0.0..=180.0).contains(&degrees) {
                return Err(IosXpcDictionary::malformed(&angle.field("value"), "is outside 0...180"));
            }
            samples.push(IosHingeAngleSample { degrees, uptime });
        }
        samples.sort_by(|a, b| a.uptime.total_cmp(&b.uptime));
        Ok(samples)
    }

    /// `streamdevicemotionstate` input: the provider refuses one without `actualInput`.
    pub fn motion_state_stream_input(side_channel: Uuid) -> XpcObject {
        let actual_input =
            XpcObject::dictionary([("updateInterval", Self::duration(Self::UPDATE_INTERVAL_NANOSECONDS))]);
        IosCoreDeviceWire::stream_input(side_channel, Some(actual_input))
    }

    /// The samples of one pushed motion-state event, oldest first. The provider names its fields
    /// `propertyA`/`B`/`C`, in the order of `DeviceMotionStateSnapshot`'s current orientation,
    /// non-flat orientation and orientation lock; measured on iPhone Duo (Xcode 27.2): portrait
    /// reads 1, landscape-left 3.
    pub fn motion_state_samples(event: &XpcObject, side_channel: Uuid) -> TrailResult<Vec<IosDeviceMotionStateSample>> {
        let mut samples = Self::elements(event, side_channel)?
            .into_iter()
            .enumerate()
            .map(|(index, element)| {
                let sample = IosXpcDictionary::new(element, format!("event.elements[{index}]"))?;
                let properties = sample.dictionary("properties")?;
                let property = |name: &str| properties.dictionary(name)?.integer("int");
                Ok(IosDeviceMotionStateSample {
                    orientation: Self::orientation(property("propertyA")?),
                    non_flat_orientation: Self::orientation(property("propertyB")?),
                    orientation_locked: property("propertyC")? != 0,
                    uptime: sample.double("timestamp")?,
                })
            })
            .collect::<TrailResult<Vec<_>>>()?;
        samples.sort_by(|a, b| a.uptime.total_cmp(&b.uptime));
        Ok(samples)
    }

    /// `UIDeviceOrientation` raw values.
    pub fn orientation(raw: i64) -> DevicePhysicalOrientation {
        match raw {
            1 => DevicePhysicalOrientation::Portrait,
            2 => DevicePhysicalOrientation::PortraitUpsideDown,
            3 => DevicePhysicalOrientation::LandscapeLeft,
            4 => DevicePhysicalOrientation::LandscapeRight,
            5 => DevicePhysicalOrientation::FaceUp,
            6 => DevicePhysicalOrientation::FaceDown,
            _ => DevicePhysicalOrientation::Unknown,
        }
    }

    fn elements(event: &XpcObject, side_channel: Uuid) -> TrailResult<Vec<XpcObject>> {
        let elements = IosCoreDeviceWire::pushed_elements(event, side_channel)?;
        if elements.len() > Self::MAXIMUM_SAMPLES_PER_EVENT {
            return Err(IosXpcDictionary::malformed("event.elements", "holds too many samples"));
        }
        Ok(elements)
    }

    /// A CoreDevice measurement in plain degrees.
    fn measurement(degrees: f64) -> XpcObject {
        let converter =
            XpcObject::dictionary([("coefficient", XpcObject::double(1.0)), ("constant", XpcObject::double(0.0))]);
        let unit =
            XpcObject::dictionary([("symbol", XpcObject::string(Self::DEGREES_SYMBOL)), ("converter", converter)]);
        XpcObject::dictionary([("value", XpcObject::double(degrees)), ("unit", unit)])
    }

    /// A CoreDevice duration: `[signed high, unsigned low]` attoseconds.
    fn duration(nanoseconds: u64) -> XpcObject {
        let attoseconds = nanoseconds.saturating_mul(1_000_000_000);
        XpcObject::array([XpcObject::int64(0), XpcObject::uint64(attoseconds)])
    }
}
