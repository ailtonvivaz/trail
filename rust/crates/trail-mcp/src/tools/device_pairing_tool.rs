//! Definitions of the tools in this group: names, text, schemas and hints.

use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use serde_json::json;

pub(crate) fn connect_device() -> Tool {
    Tool {
        name: "connect_device".into(),
        title: "Connect a device over Wi-Fi".into(),
        description: "Connects a physical device over Wi-Fi. wifi_on_device switches a USB-connected device to Wi-Fi through its cable (Android: wireless debugging; iPhone/iPad: the network switches), no code to type. address connects a paired Android device at the IP address & port its Wireless debugging screen shows. Failures carry a diagnostic: wireless_needs_cable, wireless_enable_failed, wireless_route_timeout, adb_local_network_denied (macOS Local Network access), device_untrusted, requires_unlock. Disconnect with disconnect_device.".into(),
        input_schema: schema::root_one_of(vec![schema::object(&[("deviceId", support::device_id_schema()),("operation", schema::constant_string("wifi_on_device"))], &["operation"]),schema::object(&[("address", json!({"description": "ipv4:port or [ipv6]:port.","maxLength": 64,"type": "string"})),("operation", schema::constant_string("address"))], &["operation","address"])]),
        annotations: support::mutating_annotations("Connect a device over Wi-Fi", false, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("metadata", common::response_metadata())], &["metadata"])),
        meta: None,
    }
}

pub(crate) fn disconnect_device() -> Tool {
    Tool {
        name: "disconnect_device".into(),
        title: "Disconnect Device from Wi-Fi".into(),
        description: "Drops a physical Android device's Wi-Fi route at ipv4:port or [ipv6]:port, or give deviceId to drop every Wi-Fi route of a device. Give exactly one of address or deviceId. The device stays paired and a USB route stays; connect again with connect_device.".into(),
        input_schema: schema::root_object(&[("address", json!({"description": "ipv4:port or [ipv6]:port of the route to drop. Exactly one of address or deviceId.","maxLength": 64,"type": "string"})),("deviceId", json!({"description": "Device ID, short reference or exact name: drops every Wi-Fi route of that device. Exactly one of address or deviceId.","maxLength": 256,"type": "string"}))], &[]),
        annotations: support::mutating_annotations("Disconnect Device from Wi-Fi", true, true),
        output_schema: Some(schema::root_object(&[("deviceId", schema::string()),("metadata", common::response_metadata())], &["metadata"])),
        meta: None,
    }
}
