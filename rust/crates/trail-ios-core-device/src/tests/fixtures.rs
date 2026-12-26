//! XPC builders shared by the suites.

use uuid::Uuid;

use crate::native::XpcObject;
use crate::{IosCoreDeviceScreenMap, IosCoreDeviceWire};

pub fn dictionary<const N: usize>(fields: [(&str, XpcObject); N]) -> XpcObject {
    XpcObject::dictionary(fields)
}

pub fn array(values: impl IntoIterator<Item = XpcObject>) -> XpcObject {
    XpcObject::array(values)
}

pub fn text(value: &str) -> XpcObject {
    XpcObject::string(value)
}

pub fn int(value: i64) -> XpcObject {
    XpcObject::int64(value)
}

pub fn boolean(value: bool) -> XpcObject {
    XpcObject::boolean(value)
}

pub fn double(value: f64) -> XpcObject {
    XpcObject::double(value)
}

pub fn rect(x: f64, y: f64, width: f64, height: f64) -> XpcObject {
    array([array([double(x), double(y)]), array([double(width), double(height)])])
}

pub fn pushed(channel: Uuid, elements: Vec<XpcObject>) -> XpcObject {
    dictionary([
        (IosCoreDeviceWire::SIDE_CHANNEL_KEY, text(&IosCoreDeviceWire::uuid_string(channel))),
        (
            IosCoreDeviceWire::SIDE_CHANNEL_STATUS_KEY,
            dictionary([("pushing", dictionary([("elements", array(elements))]))]),
        ),
    ])
}

pub fn two_panel_map() -> IosCoreDeviceScreenMap {
    IosCoreDeviceScreenMap::new([("LCD", 1), ("LCD-1", 3)], [])
}
