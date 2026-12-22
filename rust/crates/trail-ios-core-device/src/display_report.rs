//! Decoding and validation of the `getdisplayinfo` feature output.

use std::collections::HashSet;

use trail_base::TrailResult;
use trail_runtime::ScreenRect;

use crate::native::XpcObject;
use crate::protocol::IosCoreDeviceWire;
use crate::screen_map::IosCoreDeviceScreenMap;
use crate::xpc_dictionary::IosXpcDictionary;

/// The rotation CoreDevice reports for a display, relative to its native orientation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosCoreDeviceDisplayRotation {
    Rot0,
    Rot90,
    Rot180,
    Rot270,
}

impl IosCoreDeviceDisplayRotation {
    pub fn from_raw(raw: &str) -> Option<Self> {
        match raw {
            "rot0" => Some(Self::Rot0),
            "rot90" => Some(Self::Rot90),
            "rot180" => Some(Self::Rot180),
            "rot270" => Some(Self::Rot270),
            _ => None,
        }
    }
}

/// Backlight state CoreDevice reports per display. `InactiveOn` is a panel whose backlight is on
/// while it shows no layout; only `ActiveOn`/`ActiveDimmed` light content.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosCoreDeviceBacklight {
    ActiveOn,
    ActiveDimmed,
    InactiveOn,
    Off,
    Unknown,
}

impl IosCoreDeviceBacklight {
    pub fn from_raw(raw: &str) -> Option<Self> {
        match raw {
            "activeOn" => Some(Self::ActiveOn),
            "activeDimmed" => Some(Self::ActiveDimmed),
            "inactiveOn" => Some(Self::InactiveOn),
            "off" => Some(Self::Off),
            "unknown" => Some(Self::Unknown),
            _ => None,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::ActiveOn => "activeOn",
            Self::ActiveDimmed => "activeDimmed",
            Self::InactiveOn => "inactiveOn",
            Self::Off => "off",
            Self::Unknown => "unknown",
        }
    }

    pub fn is_lit(self) -> bool {
        matches!(self, Self::ActiveOn | Self::ActiveDimmed)
    }
}

/// One display as `displayinfo` reports it, validated.
#[derive(Debug, Clone, PartialEq)]
pub struct IosCoreDeviceDisplay {
    /// `uniqueId`; equals the universal HID service's `displayUUID` for the same panel.
    pub unique_id: String,
    /// `LCD`, `LCD-1`, `TVOut`, …: the `displayName` of the device type's `capabilities.plist`.
    pub name: String,
    /// The device type's `screenID` (iPhone Duo: cover `1`, inner `3`), from the report's
    /// `displayId` and/or the device type's display list.
    pub screen_id: Option<i64>,
    /// Layout activity. `None` on runtimes that do not report it.
    pub is_active: Option<bool>,
    pub backlight: Option<IosCoreDeviceBacklight>,
    pub is_primary: bool,
    pub is_integrated: bool,
    /// Pixels, in the display's native orientation.
    pub bounds: ScreenRect,
    pub point_scale: i64,
    pub rotation: IosCoreDeviceDisplayRotation,
}

/// How a report can be used.
///
/// idb reads "an inactive layout still lit" as mid-transition; on Xcode 27.2 the iPhone Duo keeps
/// the inactive panel's backlight `activeOn` indefinitely at rest (closed, 0°, inner
/// `active=false backlight=activeOn` for seconds), so a lit inactive panel is not a transition
/// signal here. Transitions are the settle machine's business (`IosLitPanelSettle`).
#[derive(Debug, Clone, PartialEq)]
pub enum IosCoreDeviceDisplayLayout {
    /// Activity evidence exists; `active` lists the integrated panels showing layout.
    Activity { active: Vec<IosCoreDeviceDisplay> },
    /// No display carries activity evidence (no `active`, backlight absent or `unknown`).
    Legacy,
}

/// One validated `displayinfo` report (a read, or one push of `displayinfoupdates`).
#[derive(Debug, Clone, PartialEq)]
pub struct IosCoreDeviceDisplayReport {
    pub displays: Vec<IosCoreDeviceDisplay>,
}

impl IosCoreDeviceDisplayReport {
    pub fn integrated(&self) -> impl Iterator<Item = &IosCoreDeviceDisplay> {
        self.displays.iter().filter(|display| display.is_integrated)
    }

    pub fn layout(&self) -> IosCoreDeviceDisplayLayout {
        if self.displays.iter().any(|display| display.is_active.is_some()) {
            let active = self.integrated().filter(|display| display.is_active == Some(true)).cloned().collect();
            return IosCoreDeviceDisplayLayout::Activity { active };
        }
        // Without layout activity the lit backlight is the only evidence of the active panel.
        let known = |display: &IosCoreDeviceDisplay| {
            display.backlight.is_some_and(|state| state != IosCoreDeviceBacklight::Unknown)
        };
        if !self.displays.iter().any(known) {
            return IosCoreDeviceDisplayLayout::Legacy;
        }
        let active = self
            .integrated()
            .filter(|display| display.backlight.is_some_and(IosCoreDeviceBacklight::is_lit))
            .cloned()
            .collect();
        IosCoreDeviceDisplayLayout::Activity { active }
    }

    pub fn display(&self, screen_id: i64) -> Option<&IosCoreDeviceDisplay> {
        self.displays.iter().find(|display| display.screen_id == Some(screen_id))
    }
}

pub struct IosCoreDeviceDisplayInfo;

impl IosCoreDeviceDisplayInfo {
    pub const SERVICE: &'static str = "com.apple.coredevice.feature.getdisplayinfo";
    pub const ACTION: &'static str = "com.apple.coredevice.action.displayinfo";
    pub const UPDATES_SERVICE: &'static str = "com.apple.coredevice.feature.displayinfoupdates";
    pub const UPDATES_ACTION: &'static str = "com.apple.coredevice.action.displayinfoupdates";

    const MAXIMUM_DISPLAYS: usize = 32;
    const MAXIMUM_STRING_LENGTH: usize = 1_024;

    /// Decodes a `displayinfo` reply (the CoreDevice envelope around the output).
    pub fn report_from_reply(
        reply: &XpcObject,
        screen_map: Option<&IosCoreDeviceScreenMap>,
    ) -> TrailResult<IosCoreDeviceDisplayReport> {
        Self::report(&IosCoreDeviceWire::output(reply, Self::ACTION)?, screen_map)
    }

    /// Decodes one output dictionary, as a read returns it or a push of `displayinfoupdates`
    /// carries it.
    pub fn report(
        output: &IosXpcDictionary,
        screen_map: Option<&IosCoreDeviceScreenMap>,
    ) -> TrailResult<IosCoreDeviceDisplayReport> {
        let list = output.field("displays");
        if !output.boolean("current")? {
            return Err(IosXpcDictionary::malformed(&output.field("current"), "is false"));
        }
        let records = output.array("displays")?;
        if records.len() > Self::MAXIMUM_DISPLAYS {
            return Err(IosXpcDictionary::malformed(&list, "lists too many displays"));
        }
        let mut identities = HashSet::new();
        let mut displays = Vec::with_capacity(records.len());
        for (index, record) in records.into_iter().enumerate() {
            let record = IosXpcDictionary::new(record, format!("{list}[{index}]"))?;
            let display = Self::display(&record, screen_map)?;
            if !identities.insert(display.unique_id.clone()) {
                return Err(IosXpcDictionary::malformed(&record.field("uniqueId"), "is duplicated"));
            }
            displays.push(display);
        }
        let with_activity = displays.iter().filter(|display| display.is_active.is_some()).count();
        if with_activity != 0 && with_activity != displays.len() {
            return Err(IosXpcDictionary::malformed(&list, "reports activity for only some displays"));
        }
        if displays.iter().any(|display| display.is_active == Some(true) && display.bounds.is_empty()) {
            return Err(IosXpcDictionary::malformed(&list, "has an active display with empty bounds"));
        }
        Ok(IosCoreDeviceDisplayReport { displays })
    }

    fn display(
        record: &IosXpcDictionary,
        screen_map: Option<&IosCoreDeviceScreenMap>,
    ) -> TrailResult<IosCoreDeviceDisplay> {
        let malformed = |key: &str, problem: &str| IosXpcDictionary::malformed(&record.field(key), problem);
        let unique_id = record.string("uniqueId")?;
        if unique_id.is_empty() || unique_id.len() > Self::MAXIMUM_STRING_LENGTH {
            return Err(malformed("uniqueId", "is empty or too long"));
        }
        let name = record.string("name")?;
        if name.len() > Self::MAXIMUM_STRING_LENGTH {
            return Err(malformed("name", "is too long"));
        }
        let point_scale = record.integer("pointScale")?;
        if point_scale <= 0 {
            return Err(malformed("pointScale", "is not positive"));
        }
        let kind = record.dictionary("type")?;
        if kind.object.entry_count() != 1 {
            return Err(malformed("type", "does not name exactly one display type"));
        }
        let rotation = IosCoreDeviceDisplayRotation::from_raw(&record.string("currentOrientation")?)
            .ok_or_else(|| malformed("currentOrientation", "is not a known rotation"))?;
        let backlight = record
            .optional_string("backlightState")?
            .map(|value| {
                IosCoreDeviceBacklight::from_raw(&value)
                    .ok_or_else(|| malformed("backlightState", "is not a known backlight state"))
            })
            .transpose()?;
        let screen_id = Self::screen_id(record, &name, screen_map)?;
        Ok(IosCoreDeviceDisplay {
            screen_id,
            is_active: record.optional_boolean("active")?,
            backlight,
            is_primary: record.boolean("primary")?,
            is_integrated: kind.optional_value("integrated").is_some(),
            bounds: Self::rectangle(&record.array("bounds")?, &record.field("bounds"))?,
            unique_id,
            name,
            point_scale,
            rotation,
        })
    }

    /// The report's own `displayId` (Xcode 27.2 sends the device type's `screenID` there), checked
    /// against the device type's display list when both are known; the list alone otherwise.
    fn screen_id(
        record: &IosXpcDictionary,
        name: &str,
        screen_map: Option<&IosCoreDeviceScreenMap>,
    ) -> TrailResult<Option<i64>> {
        let reported = record.optional_integer("displayId")?;
        let listed = screen_map.and_then(|map| map.screen_ids_by_name.get(name).copied());
        if let (Some(reported), Some(listed)) = (reported, listed)
            && reported != listed
        {
            return Err(IosXpcDictionary::malformed(
                &record.field("displayId"),
                &format!("is {reported} but the device type lists {name} as screen {listed}"),
            ));
        }
        Ok(reported.or(listed))
    }

    /// Bounds arrive as `[[x, y], [width, height]]`.
    fn rectangle(value: &[XpcObject], path: &str) -> TrailResult<ScreenRect> {
        if value.len() != 2 {
            return Err(IosXpcDictionary::malformed(path, "is not [[x, y], [w, h]]"));
        }
        let mut numbers = [0.0; 4];
        for (index, pair) in value.iter().enumerate() {
            let Some(pair) = pair.as_array().filter(|pair| pair.len() == 2) else {
                return Err(IosXpcDictionary::malformed(&format!("{path}[{index}]"), "is not a pair"));
            };
            for (position, number) in pair.iter().enumerate() {
                numbers[index * 2 + position] =
                    IosXpcDictionary::double_value(number, &format!("{path}[{index}][{position}]"))?;
            }
        }
        let [x, y, width, height] = numbers;
        if width < 0.0 || height < 0.0 {
            return Err(IosXpcDictionary::malformed(path, "has a negative size"));
        }
        ScreenRect::new(x, y, width, height)
    }
}
