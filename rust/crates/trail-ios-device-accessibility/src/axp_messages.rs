//! The `AXPTranslator` requests and responses the service speaks.

use crate::binary_plist::{BinaryPlistEntry, BinaryPlistValue};
use crate::keyed_archive::{KeyedArchive, KeyedArchiveEntry, KeyedArchiveValue};
use crate::keyed_archive_builder::KeyedArchiveBuilder;

/// Request types of `AXPTranslatorRequest` (`requestType`). Type 11 (tree dump) is deliberately
/// absent: the service drops the connection when the host sends it, so the client has no way to ask
/// for it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AxpRequestType {
    ApplicationObject = 1,
    Attribute = 2,
    CanSetAttribute = 3,
    FrontmostApplication = 4,
    Attributes = 5,
    HitTest = 6,
    Action = 7,
    SetAttribute = 8,
    SupportedActions = 9,
}

impl AxpRequestType {
    const ALL: [Self; 9] = [
        Self::ApplicationObject,
        Self::Attribute,
        Self::CanSetAttribute,
        Self::FrontmostApplication,
        Self::Attributes,
        Self::HitTest,
        Self::Action,
        Self::SetAttribute,
        Self::SupportedActions,
    ];

    pub fn raw_value(self) -> i64 {
        self as i64
    }

    pub fn from_raw_value(raw: i64) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.raw_value() == raw)
    }
}

/// Attribute numbers of the `AXPTranslator` vocabulary Trail reads.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AxpAttribute {
    ActivationPoint = 1,
    Children = 8,
    NavigationOrder = 9,
    Frame = 21,
    Help = 23,
    Identifier = 25,
    IsElement = 26,
    IsEnabled = 27,
    IsFocused = 28,
    IsSelected = 30,
    IsVisible = 32,
    Label = 33,
    Placeholder = 42,
    Role = 45,
    Value = 53,
    AutomationType = 61,
    ValueDescription = 64,
    IsRemote = 66,
    RemotePid = 69,
    Traits = 77,
}

impl AxpAttribute {
    pub const ALL: [Self; 20] = [
        Self::ActivationPoint,
        Self::Children,
        Self::NavigationOrder,
        Self::Frame,
        Self::Help,
        Self::Identifier,
        Self::IsElement,
        Self::IsEnabled,
        Self::IsFocused,
        Self::IsSelected,
        Self::IsVisible,
        Self::Label,
        Self::Placeholder,
        Self::Role,
        Self::Value,
        Self::AutomationType,
        Self::ValueDescription,
        Self::IsRemote,
        Self::RemotePid,
        Self::Traits,
    ];

    /// Attributes asked for each element of a walk, one request per element.
    pub const WALK: [Self; 20] = [
        Self::Children,
        Self::NavigationOrder,
        Self::Frame,
        Self::ActivationPoint,
        Self::Label,
        Self::Value,
        Self::IsElement,
        Self::Identifier,
        Self::AutomationType,
        Self::Traits,
        Self::IsEnabled,
        Self::IsSelected,
        Self::IsFocused,
        Self::Placeholder,
        Self::ValueDescription,
        Self::IsVisible,
        Self::IsRemote,
        Self::RemotePid,
        Self::Role,
        Self::Help,
    ];

    pub fn raw_value(self) -> i64 {
        self as i64
    }
}

/// Identity of an accessibility element on the phone: its process and an opaque object id.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AxpTranslationObject {
    pub pid: i64,
    pub object_id: u64,
    pub is_application_element: bool,
}

/// The phone's answer to one request, or one of its notifications.
#[derive(Debug, Clone, PartialEq)]
pub struct AxpTranslatorResponse {
    pub request_type: i64,
    pub attribute: i64,
    pub notification: i64,
    pub error: i64,
    pub object: Option<AxpTranslationObject>,
    pub result: KeyedArchiveValue,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AxpTranslatorRequest {
    pub request_type: AxpRequestType,
    pub attribute: i64,
    pub action: i64,
    pub object: Option<AxpTranslationObject>,
    pub parameters: Option<KeyedArchiveValue>,
}

fn parameter(key: &str, value: KeyedArchiveValue) -> KeyedArchiveEntry {
    KeyedArchiveEntry::new(KeyedArchiveValue::String(key.to_owned()), value)
}

impl AxpTranslatorRequest {
    pub fn new(request_type: AxpRequestType) -> Self {
        Self { request_type, attribute: 0, action: 0, object: None, parameters: None }
    }

    /// Request for the attributes of one element (type 5).
    pub fn attributes(object: AxpTranslationObject) -> Self {
        Self::attributes_of(object, &AxpAttribute::WALK)
    }

    pub fn attributes_of(object: AxpTranslationObject, attributes: &[AxpAttribute]) -> Self {
        let numbers = attributes.iter().map(|attribute| KeyedArchiveValue::Integer(attribute.raw_value())).collect();
        Self {
            object: Some(object),
            parameters: Some(KeyedArchiveValue::Dictionary(vec![parameter(
                "attributes",
                KeyedArchiveValue::Array(numbers),
            )])),
            ..Self::new(AxpRequestType::Attributes)
        }
    }

    /// Request for the root element of the app with process id `pid` (type 1).
    pub fn application_object(pid: i64) -> Self {
        Self {
            parameters: Some(KeyedArchiveValue::Dictionary(vec![parameter("pid", KeyedArchiveValue::Integer(pid))])),
            ..Self::new(AxpRequestType::ApplicationObject)
        }
    }

    /// Request for the element at a point of the screen (type 6), in the UI's coordinate space. The
    /// service wants a throwaway translation object (pid 0, random id) and the display id.
    pub fn hit_test(x: f64, y: f64) -> Self {
        let throwaway = AxpTranslationObject {
            pid: 0,
            object_id: (uuid::Uuid::new_v4().as_u128() as u64).max(1),
            is_application_element: false,
        };
        Self {
            object: Some(throwaway),
            parameters: Some(KeyedArchiveValue::Dictionary(vec![
                parameter("point", KeyedArchiveValue::Point { x, y }),
                parameter("displayId", KeyedArchiveValue::Integer(0)),
            ])),
            ..Self::new(AxpRequestType::HitTest)
        }
    }
}

pub struct AxpCodec;

impl AxpCodec {
    /// `clientType` sent in every request: the automation view of the tree.
    pub const AUTOMATION_CLIENT_TYPE: i64 = 2;

    /// Archives the request the way `processDataFromHost:` wants it: the request archive, wrapped as
    /// `NSData` in a second archive.
    pub fn encode_host_payload(request: &AxpTranslatorRequest) -> Vec<u8> {
        KeyedArchive::encode(&KeyedArchiveValue::Data(Self::encode_request(request)))
    }

    pub fn encode_request(request: &AxpTranslatorRequest) -> Vec<u8> {
        let mut builder = KeyedArchiveBuilder::new();
        let root = builder.reserve();
        let mut fields = vec![
            BinaryPlistEntry::new("requestType", BinaryPlistValue::Integer(request.request_type.raw_value())),
            BinaryPlistEntry::new("attributeType", BinaryPlistValue::Integer(request.attribute)),
            BinaryPlistEntry::new("actionType", BinaryPlistValue::Integer(request.action)),
            BinaryPlistEntry::new("clientType", BinaryPlistValue::Integer(Self::AUTOMATION_CLIENT_TYPE)),
        ];
        let translation = match &request.object {
            Some(object) => {
                let object_id = builder.add_plist(BinaryPlistValue::Integer(object.object_id as i64));
                let class = builder.class_reference("AXPTranslationObject");
                let translation = vec![
                    BinaryPlistEntry::new("$class", class),
                    BinaryPlistEntry::new("bridgeDelegateToken", BinaryPlistValue::Uid(0)),
                    BinaryPlistEntry::new("didPopuldateAppInfo", BinaryPlistValue::Bool(false)),
                    BinaryPlistEntry::new(
                        "isApplicationElement",
                        BinaryPlistValue::Bool(object.is_application_element),
                    ),
                    BinaryPlistEntry::new("objectID", BinaryPlistValue::Uid(object_id as u64)),
                    BinaryPlistEntry::new("pid", BinaryPlistValue::Integer(object.pid)),
                    BinaryPlistEntry::new("rawElementData", BinaryPlistValue::Uid(0)),
                ];
                builder.add_plist(BinaryPlistValue::Dictionary(translation))
            }
            None => 0,
        };
        fields.push(BinaryPlistEntry::new("translation", BinaryPlistValue::Uid(translation as u64)));
        let parameters = request.parameters.as_ref().map_or(0, |parameters| builder.add(parameters));
        fields.push(BinaryPlistEntry::new("parameters", BinaryPlistValue::Uid(parameters as u64)));
        let class = builder.class_reference("AXPTranslatorRequest");
        fields.push(BinaryPlistEntry::new("$class", class));
        builder.set(root, BinaryPlistValue::Dictionary(fields));
        builder.finish(root)
    }

    /// Decodes the argument of `processDataFromRemoteDevice:` (archive of `NSData` holding an
    /// archived response). `None` when the bytes are not that shape.
    pub fn decode_remote_payload(argument: &[u8]) -> Option<AxpTranslatorResponse> {
        // Bytes of another shape are the answer `None` stands for; the caller logs it.
        let Ok(KeyedArchiveValue::Data(inner)) = KeyedArchive::decode(argument) else { return None };
        let Ok(KeyedArchiveValue::Response(response)) = KeyedArchive::decode(&inner) else { return None };
        Some(*response)
    }
}
