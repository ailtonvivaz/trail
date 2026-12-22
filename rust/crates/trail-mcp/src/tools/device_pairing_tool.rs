//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::decode;
use crate::common;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, operation, refuse};
use serde::{Deserialize, Serialize};
use serde_json::json;
use trail_api as api;
use trail_client_models::{PhysicalDeviceConnectionResult, ResponseMetadata};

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

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("connect_device", connect);
    handlers.tool("disconnect_device", disconnect);
}

#[derive(Clone, Copy)]
enum Connection {
    WifiOnDevice,
    Address,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceArguments {
    device_id: Option<String>,
}

#[derive(Deserialize)]
struct AddressArguments {
    address: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DisconnectArguments {
    address: Option<String>,
    device_id: Option<String>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct ConnectionOutput<'a> {
    #[serde(skip_serializing_if = "Option::is_none")]
    device_id: Option<&'a str>,
    metadata: &'a ResponseMetadata,
}

impl<'a> ConnectionOutput<'a> {
    fn new(result: &'a PhysicalDeviceConnectionResult) -> Self {
        Self { device_id: result.device_id.as_deref(), metadata: &result.metadata }
    }
}

async fn connect(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let (connection, keys) = operation(
        &arguments,
        &[("wifi_on_device", Connection::WifiOnDevice, &["deviceId"]), ("address", Connection::Address, &["address"])],
        "connect_device operation must be one of: wifi_on_device, address.",
    )?;
    match connection {
        Connection::WifiOnDevice => {
            let arguments: DeviceArguments = decode(arguments, &keys)?;
            let device = context.device(arguments.device_id.as_deref())?;
            let result = context.client.use_device_over_wifi(&device).await?;
            let text = match &result.device_id {
                Some(id) => format!("{id} is set up for Wi-Fi."),
                None => "The device's Wi-Fi is on.".to_owned(),
            };
            answer(&text, &ConnectionOutput::new(&result))
        }
        Connection::Address => {
            let arguments: AddressArguments = decode(arguments, &keys)?;
            if arguments.address.is_empty() {
                return refuse("address must not be empty.");
            }
            let result =
                context.client.connect_physical_device(api::DevicePlatform::Android, &arguments.address).await?;
            let text = match &result.device_id {
                Some(id) => format!("{id} is connected over Wi-Fi."),
                None => "Connected over Wi-Fi.".to_owned(),
            };
            answer(&text, &ConnectionOutput::new(&result))
        }
    }
}

async fn disconnect(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments: DisconnectArguments = decode(arguments, &["address", "deviceId"])?;
    match (arguments.address, arguments.device_id) {
        (None, Some(device)) => {
            if device.is_empty() {
                return refuse("deviceId must not be empty.");
            }
            let result = context.client.disconnect_device_wifi(&device).await?;
            let named = result.device_id.as_deref().unwrap_or(&device);
            answer(&format!("Wi-Fi of {named} disconnected."), &ConnectionOutput::new(&result))
        }
        (Some(address), None) => {
            if address.is_empty() {
                return refuse("address must not be empty.");
            }
            let result = context.client.disconnect_physical_device(api::DevicePlatform::Android, &address).await?;
            answer("Wi-Fi route dropped.", &ConnectionOutput::new(&result))
        }
        _ => refuse("Give exactly one of address or deviceId."),
    }
}
