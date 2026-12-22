//! The CoreDevice DDI action envelope shared by every simulator feature service
//! (`getdisplayinfo`, `displayinfoupdates`, `monitormotion`), and the reply around its output.
//!
//! Shapes derived from idb's `FBSimulatorControl/CoreDevice/CoreDeviceEnvelope.swift` and
//! `CoreDeviceSession.swift` (MIT, Meta), confirmed against Xcode 27.2.

use std::path::Path;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{LOG, read_property_list};
use trail_logging::LogValue;
use uuid::Uuid;

use crate::native::XpcObject;
use crate::xpc_dictionary::IosXpcDictionary;

/// The installed CoreDevice framework version, which every action request declares.
///
/// The guest's DDI providers compare it with their own; a request without it is refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IosCoreDeviceVersion {
    pub string: String,
    pub components: Vec<u64>,
}

impl IosCoreDeviceVersion {
    pub const FRAMEWORK_PATH: &'static str = "/Library/Developer/PrivateFrameworks/CoreDevice.framework";

    /// Parses a dotted version such as `651.13.4`; every component must be an unsigned integer.
    pub fn parse(string: &str) -> TrailResult<Self> {
        let components: Result<Vec<u64>, _> = string.split('.').map(str::parse).collect();
        let Ok(components) = components else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The installed CoreDevice framework reports an unreadable version.",
            )
            .detail("version", string));
        };
        Ok(Self { string: string.to_owned(), components })
    }

    pub fn installed() -> TrailResult<Self> {
        let info = read_property_list(&Path::new(Self::FRAMEWORK_PATH).join("Resources/Info.plist"));
        let version = info.as_ref().and_then(|info| info.get("CFBundleVersion")).and_then(plist::Value::as_string);
        let Some(version) = version else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The CoreDevice framework is not installed on this Mac.",
            ));
        };
        Self::parse(version)
    }

    pub fn xpc_value(&self) -> XpcObject {
        XpcObject::dictionary([
            ("components", XpcObject::array(self.components.iter().map(|component| XpcObject::uint64(*component)))),
            ("originalComponentsCount", XpcObject::int64(self.components.len() as i64)),
            ("stringValue", XpcObject::string(&self.string)),
        ])
    }
}

pub struct IosCoreDeviceWire;

impl IosCoreDeviceWire {
    pub const PROTOCOL_VERSION: i64 = 1;
    /// Set on the acknowledgement of a pushed event; `true` asks the provider to end the stream.
    pub const CANCELLATION_KEY: &'static str = "CoreDevice.XPCMessageKey.cancellationRequested";
    pub const SIDE_CHANNEL_KEY: &'static str = "XPCSideChannel.uniqueIdentifier";
    pub const SIDE_CHANNEL_STATUS_KEY: &'static str = "CoreDevice.XPCMessageKey.sideChannelStatus";

    pub fn request(
        action: &str,
        device_identifier: &str,
        version: &IosCoreDeviceVersion,
        input: Option<XpcObject>,
        invocation_identifier: Uuid,
    ) -> XpcObject {
        XpcObject::dictionary([
            ("CoreDevice.actionIdentifier", XpcObject::string(action)),
            ("CoreDevice.deviceIdentifier", XpcObject::string(device_identifier)),
            ("CoreDevice.invocationIdentifier", XpcObject::string(&Self::uuid_string(invocation_identifier))),
            ("CoreDevice.CoreDeviceDDIProtocolVersion", XpcObject::int64(Self::PROTOCOL_VERSION)),
            ("CoreDevice.coreDeviceVersion", version.xpc_value()),
            ("CoreDevice.input", input.unwrap_or_else(|| XpcObject::dictionary([]))),
        ])
    }

    /// The upper-case hyphenated text CoreDevice identifies invocations and side channels by.
    pub fn uuid_string(uuid: Uuid) -> String {
        uuid.hyphenated().to_string().to_uppercase()
    }

    /// The input of a streaming action: the action's own input and the side channel the provider
    /// tags every pushed event with.
    pub fn stream_input(side_channel: Uuid, actual_input: Option<XpcObject>) -> XpcObject {
        let proxy = XpcObject::dictionary([("sideChannel", XpcObject::uuid(side_channel.as_bytes()))]);
        XpcObject::dictionary([
            ("actualInput", actual_input.unwrap_or_else(|| XpcObject::dictionary([]))),
            ("streamProxy", proxy),
        ])
    }

    /// The feature's output from a reply. A provider error wins over any output beside it.
    pub fn output(reply: &XpcObject, action: &str) -> TrailResult<IosXpcDictionary> {
        let reply = IosXpcDictionary::new(reply.clone(), "reply")?;
        if let Some(error) = reply.optional_value("CoreDevice.error") {
            return Err(Self::provider_error(error, action));
        }
        reply.dictionary("CoreDevice.output")
    }

    /// Checks a reply whose output the caller does not read, such as a stream's final reply.
    pub fn validate(reply: &XpcObject, action: &str) -> TrailResult<()> {
        let reply = IosXpcDictionary::new(reply.clone(), "reply")?;
        match reply.optional_value("CoreDevice.error") {
            Some(error) => Err(Self::provider_error(error, action)),
            None => Ok(()),
        }
    }

    /// The elements of one pushed stream event, after checking it belongs to `side_channel`.
    pub fn pushed_elements(event: &XpcObject, side_channel: Uuid) -> TrailResult<Vec<XpcObject>> {
        let event = IosXpcDictionary::new(event.clone(), "event")?;
        let channel = event.string(Self::SIDE_CHANNEL_KEY)?;
        // Only the hyphenated form is a side channel identifier.
        if channel.len() != 36 || Uuid::parse_str(&channel).ok() != Some(side_channel) {
            return Err(IosXpcDictionary::malformed(
                &event.field(Self::SIDE_CHANNEL_KEY),
                "belongs to another side channel",
            ));
        }
        event.dictionary(Self::SIDE_CHANNEL_STATUS_KEY)?.dictionary("pushing")?.array("elements")
    }

    fn provider_error(error: XpcObject, action: &str) -> TrailError {
        let fields = IosXpcDictionary::new(error, "CoreDevice.error").ok();
        let domain =
            fields.as_ref().and_then(|fields| fields.string("domain").ok()).unwrap_or_else(|| "unknown".to_owned());
        let code = fields
            .as_ref()
            .and_then(|fields| fields.integer("code").ok())
            .map_or_else(|| "unknown".to_owned(), |code| code.to_string());
        LOG.debug(
            "CoreDevice action failed",
            &[
                ("action", LogValue::private(action)),
                ("domain", LogValue::private(&domain)),
                ("code", LogValue::private(&code)),
            ],
        );
        TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator CoreDevice service refused the request.")
            .retryable(true)
            .detail("action", action)
            .detail("domain", domain)
            .detail("code", code)
    }
}
