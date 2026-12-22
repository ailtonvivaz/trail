//! Captured bodies, HAR export, event backfill and network conditions.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde::de::{DeserializeOwned, Error as _};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use sha2::{Digest as _, Sha256};
use trail_api as api;

use super::network_event_models::{NetworkEvent, NetworkEventKind};
use super::network_flow_models::NetworkBodyDirection;
use crate::{
    ResponseMetadata, TrailClientError, TrailClientErrorCode, TrailErrorDetail,
    TrailProtocolVersion, is_control_scalar, trimmed,
};

const MAXIMUM_CAPTURED_BODY_BYTES: i64 = 10 * 1_024 * 1_024;

fn invalid(field: &str, code: TrailClientErrorCode) -> TrailClientError {
    TrailClientError::new(code, "The Network artifact data is invalid.")
        .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn invalid_argument(field: &str) -> TrailClientError {
    invalid(field, TrailClientErrorCode::InvalidArgument)
}

fn is_bounded_text(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty()
        && value.len() <= maximum_bytes
        && trimmed(value) == value
        && !value.chars().any(is_control_scalar)
}

fn validate_traffic_id(value: &str) -> Result<(), TrailClientError> {
    if is_bounded_text(value, 255) {
        Ok(())
    } else {
        Err(invalid_argument("trafficId"))
    }
}

fn is_canonical_digest(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

fn write_base64<S: Serializer>(data: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&BASE64.encode(data))
}

fn read_base64<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
    let text = String::deserialize(deserializer)?;
    BASE64.decode(text).map_err(D::Error::custom)
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkBodyReference {
    pub sha256: String,
    pub byte_count: i64,
    pub captured_count: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub media_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub charset: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content_encoding: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filename: Option<String>,
    pub truncated: bool,
}

/// The optional descriptions a body reference may carry.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NetworkBodyDescription {
    pub media_type: Option<String>,
    pub charset: Option<String>,
    pub content_encoding: Option<String>,
    pub filename: Option<String>,
}

impl NetworkBodyReference {
    pub fn new(
        sha256: impl Into<String>,
        byte_count: i64,
        captured_count: i64,
        description: NetworkBodyDescription,
        truncated: bool,
    ) -> Result<Self, TrailClientError> {
        let sha256 = sha256.into();
        let bounded = |value: &Option<String>, maximum: usize| {
            value.as_deref().is_none_or(|v| is_bounded_text(v, maximum))
        };
        if !is_canonical_digest(&sha256)
            || byte_count < 0
            || !(0..=MAXIMUM_CAPTURED_BODY_BYTES).contains(&captured_count)
            || captured_count > byte_count
            || truncated != (captured_count < byte_count)
            || !bounded(&description.media_type, 1_024)
            || !bounded(&description.charset, 256)
            || !bounded(&description.content_encoding, 256)
            || !bounded(&description.filename, 4_096)
        {
            return Err(invalid_argument("reference"));
        }
        Ok(Self {
            sha256,
            byte_count,
            captured_count,
            media_type: description.media_type,
            charset: description.charset,
            content_encoding: description.content_encoding,
            filename: description.filename,
            truncated,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkBodyReference {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            sha256: String,
            byte_count: i64,
            captured_count: i64,
            media_type: Option<String>,
            charset: Option<String>,
            content_encoding: Option<String>,
            filename: Option<String>,
            truncated: bool,
        }
        let raw = Raw::deserialize(deserializer)?;
        let description = NetworkBodyDescription {
            media_type: raw.media_type,
            charset: raw.charset,
            content_encoding: raw.content_encoding,
            filename: raw.filename,
        };
        Self::new(
            raw.sha256,
            raw.byte_count,
            raw.captured_count,
            description,
            raw.truncated,
        )
        .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkBodyReadResult {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    pub reference: NetworkBodyReference,
    #[serde(serialize_with = "write_base64")]
    pub data: Vec<u8>,
    pub protocol_version: TrailProtocolVersion,
}

impl NetworkBodyReadResult {
    /// Checks that `data` is exactly what `reference` names.
    pub fn new(
        traffic_id: impl Into<String>,
        reference: NetworkBodyReference,
        data: Vec<u8>,
        protocol_version: TrailProtocolVersion,
    ) -> Result<Self, TrailClientError> {
        let traffic_id = traffic_id.into();
        validate_traffic_id(&traffic_id)?;
        if i64::try_from(data.len()) != Ok(reference.captured_count)
            || sha256_hex(&data) != reference.sha256
        {
            return Err(invalid("data", TrailClientErrorCode::ProtocolMismatch));
        }
        Ok(Self {
            traffic_id,
            reference,
            data,
            protocol_version,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkBodyReadResult {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            #[serde(rename = "trafficId")]
            traffic_id: String,
            reference: NetworkBodyReference,
            #[serde(deserialize_with = "read_base64")]
            data: Vec<u8>,
            protocol_version: TrailProtocolVersion,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.traffic_id,
            raw.reference,
            raw.data,
            raw.protocol_version,
        )
        .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkHARExportResult {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    #[serde(serialize_with = "write_base64")]
    pub data: Vec<u8>,
    pub protocol_version: TrailProtocolVersion,
}

impl NetworkHARExportResult {
    /// `data` must be a JSON document.
    pub fn new(
        traffic_id: impl Into<String>,
        data: Vec<u8>,
        protocol_version: TrailProtocolVersion,
    ) -> Result<Self, TrailClientError> {
        let traffic_id = traffic_id.into();
        validate_traffic_id(&traffic_id)?;
        let is_document = serde_json::from_slice::<serde_json::Value>(&data)
            .is_ok_and(|value| value.is_object() || value.is_array());
        if !is_document {
            return Err(invalid("data", TrailClientErrorCode::ProtocolMismatch));
        }
        Ok(Self {
            traffic_id,
            data,
            protocol_version,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkHARExportResult {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            #[serde(rename = "trafficId")]
            traffic_id: String,
            #[serde(deserialize_with = "read_base64")]
            data: Vec<u8>,
            protocol_version: TrailProtocolVersion,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.traffic_id, raw.data, raw.protocol_version).map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkEventBackfillResult {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    pub events: Vec<NetworkEvent>,
    pub metadata: ResponseMetadata,
}

impl NetworkEventBackfillResult {
    pub fn new(
        traffic_id: impl Into<String>,
        events: Vec<NetworkEvent>,
        metadata: ResponseMetadata,
    ) -> Result<Self, TrailClientError> {
        let traffic_id = traffic_id.into();
        validate_traffic_id(&traffic_id)?;
        if events.len() > 5_000 {
            return Err(invalid("events", TrailClientErrorCode::ProtocolMismatch));
        }
        Ok(Self {
            traffic_id,
            events,
            metadata,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkEventBackfillResult {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "trafficId")]
            traffic_id: String,
            events: Vec<NetworkEvent>,
            metadata: ResponseMetadata,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.traffic_id, raw.events, raw.metadata).map_err(D::Error::custom)
    }
}

impl NetworkEventBackfillResult {
    /// The retained body of one flow's request or response; the latest event wins.
    pub fn body_reference(
        &self,
        flow_id: &str,
        direction: NetworkBodyDirection,
    ) -> Option<&NetworkBodyReference> {
        let kind = match direction {
            NetworkBodyDirection::Request => NetworkEventKind::Request,
            NetworkBodyDirection::Response => NetworkEventKind::Response,
        };
        let event = self
            .events
            .iter()
            .rev()
            .find(|event| event.flow_id == flow_id && event.kind == kind)?;
        event.body.as_ref()?.reference.as_ref()
    }
}

crate::wire_enum! {
    NetworkConditionProfile {
        Unlimited => "unlimited",
        Wifi => "wifi",
        FourG => "4g",
        ThreeG => "3g",
        Edge => "edge",
        Offline => "offline",
        Custom => "custom",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
#[non_exhaustive]
pub struct NetworkCondition {
    pub profile: NetworkConditionProfile,
    pub down_kbps: i64,
    pub up_kbps: i64,
    #[serde(rename = "latencyMs")]
    pub latency_milliseconds: i64,
    #[serde(serialize_with = "crate::numbers")]
    pub loss: f64,
    pub offline: bool,
}

impl NetworkCondition {
    /// A profile other than `custom` must carry exactly its own values.
    pub fn new(
        profile: NetworkConditionProfile,
        down_kbps: i64,
        up_kbps: i64,
        latency_milliseconds: i64,
        loss: f64,
        offline: bool,
    ) -> Result<Self, TrailClientError> {
        let silent = down_kbps == 0 && up_kbps == 0 && latency_milliseconds == 0 && loss == 0.0;
        if !(0..=100_000_000).contains(&down_kbps)
            || !(0..=100_000_000).contains(&up_kbps)
            || !(0..=600_000).contains(&latency_milliseconds)
            || !loss.is_finite()
            || !(0.0..=1.0).contains(&loss)
            || (offline && !silent)
        {
            return Err(invalid_argument("condition"));
        }
        let condition = Self {
            profile,
            down_kbps,
            up_kbps,
            latency_milliseconds,
            loss,
            offline,
        };
        if profile != NetworkConditionProfile::Custom && condition != Self::canonical(profile) {
            return Err(invalid_argument("profile"));
        }
        Ok(condition)
    }

    /// The named profile's values; `custom` has none.
    pub fn preset(profile: NetworkConditionProfile) -> Result<Self, TrailClientError> {
        if profile == NetworkConditionProfile::Custom {
            return Err(invalid_argument("profile"));
        }
        Ok(Self::canonical(profile))
    }

    pub fn unlimited() -> Self {
        Self::canonical(NetworkConditionProfile::Unlimited)
    }

    fn canonical(profile: NetworkConditionProfile) -> Self {
        use NetworkConditionProfile as Profile;
        let (down_kbps, up_kbps, latency_milliseconds, offline) = match profile {
            Profile::Unlimited | Profile::Custom => (0, 0, 0, false),
            Profile::Wifi => (40_000, 40_000, 2, false),
            Profile::FourG => (12_000, 12_000, 50, false),
            Profile::ThreeG => (1_500, 1_500, 200, false),
            Profile::Edge => (240, 240, 400, false),
            Profile::Offline => (0, 0, 0, true),
        };
        Self {
            profile,
            down_kbps,
            up_kbps,
            latency_milliseconds,
            loss: 0.0,
            offline,
        }
    }
}

impl<'de> Deserialize<'de> for NetworkCondition {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            profile: NetworkConditionProfile,
            down_kbps: i64,
            up_kbps: i64,
            #[serde(rename = "latencyMs")]
            latency_milliseconds: i64,
            loss: f64,
            offline: bool,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.profile,
            raw.down_kbps,
            raw.up_kbps,
            raw.latency_milliseconds,
            raw.loss,
            raw.offline,
        )
        .map_err(D::Error::custom)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[non_exhaustive]
pub struct NetworkConditionState {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    pub condition: NetworkCondition,
    pub generation: u64,
    pub metadata: ResponseMetadata,
}

impl NetworkConditionState {
    pub fn new(
        traffic_id: impl Into<String>,
        condition: NetworkCondition,
        generation: u64,
        metadata: ResponseMetadata,
    ) -> Result<Self, TrailClientError> {
        let traffic_id = traffic_id.into();
        validate_traffic_id(&traffic_id)?;
        Ok(Self {
            traffic_id,
            condition,
            generation,
            metadata,
        })
    }
}

impl<'de> Deserialize<'de> for NetworkConditionState {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            #[serde(rename = "trafficId")]
            traffic_id: String,
            condition: NetworkCondition,
            generation: u64,
            metadata: ResponseMetadata,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(raw.traffic_id, raw.condition, raw.generation, raw.metadata)
            .map_err(D::Error::custom)
    }
}

// --- Wire ---

/// Reads a wire value through the model's own checked decoding.
fn decode_checked<Model: DeserializeOwned>(
    source: &impl Serialize,
    field: &str,
) -> Result<Model, TrailClientError> {
    serde_json::to_value(source)
        .and_then(serde_json::from_value)
        .map_err(|_| {
            TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned invalid Desktop parity data.",
            )
            .with_details(vec![TrailErrorDetail::new("field", field)])
        })
}

impl TryFrom<api::NetworkEventBackfillResponse> for NetworkEventBackfillResult {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkEventBackfillResponse) -> Result<Self, TrailClientError> {
        decode_checked(&source, "networkBackfill")
    }
}

impl TryFrom<api::NetworkConditionStateResponse> for NetworkConditionState {
    type Error = TrailClientError;

    fn try_from(source: api::NetworkConditionStateResponse) -> Result<Self, TrailClientError> {
        decode_checked(&source, "networkCondition")
    }
}

impl From<&NetworkBodyReference> for api::NetworkBodyReference {
    fn from(source: &NetworkBodyReference) -> Self {
        Self {
            sha256: source.sha256.clone(),
            byte_count: source.byte_count,
            captured_count: source.captured_count,
            media_type: source.media_type.clone(),
            charset: source.charset.clone(),
            content_encoding: source.content_encoding.clone(),
            filename: source.filename.clone(),
            truncated: source.truncated,
        }
    }
}

impl From<&NetworkCondition> for api::NetworkCondition {
    fn from(source: &NetworkCondition) -> Self {
        use api::NetworkConditionProfile as Wire;
        let profile = match source.profile {
            NetworkConditionProfile::Unlimited => Wire::Unlimited,
            NetworkConditionProfile::Wifi => Wire::Wifi,
            NetworkConditionProfile::FourG => Wire::V4g,
            NetworkConditionProfile::ThreeG => Wire::V3g,
            NetworkConditionProfile::Edge => Wire::Edge,
            NetworkConditionProfile::Offline => Wire::Offline,
            NetworkConditionProfile::Custom => Wire::Custom,
        };
        Self {
            profile,
            down_kbps: source.down_kbps,
            up_kbps: source.up_kbps,
            latency_ms: source.latency_milliseconds,
            loss: source.loss,
            offline: source.offline,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::NetworkBodySummary;
    use serde_json::json;

    const BODY_DIGEST: &str = "230d8358dc8e8890b4c58deeb62912ee2f20357ae92a5cc861b98e68fe31acb5";

    fn reference(digit: char) -> NetworkBodyReference {
        let description = NetworkBodyDescription {
            media_type: Some("application/json".into()),
            ..Default::default()
        };
        NetworkBodyReference::new(digit.to_string().repeat(64), 10, 10, description, false).unwrap()
    }

    fn summary(reference: &NetworkBodyReference) -> Option<NetworkBodySummary> {
        Some(
            NetworkBodySummary::new(
                reference.byte_count,
                reference.captured_count,
                false,
                Some("application/json".into()),
                Some(reference.clone()),
            )
            .unwrap(),
        )
    }

    fn metadata() -> ResponseMetadata {
        ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "backfill".into(),
        }
    }

    #[test]
    fn body_integrity_and_canonical_conditioner_profiles_hold() {
        let description = NetworkBodyDescription {
            media_type: Some("text/plain".into()),
            charset: Some("utf-8".into()),
            ..Default::default()
        };
        let reference = NetworkBodyReference::new(BODY_DIGEST, 4, 4, description, false).unwrap();
        let result = NetworkBodyReadResult::new(
            "capture-one",
            reference.clone(),
            b"body".to_vec(),
            TrailProtocolVersion::CURRENT,
        )
        .unwrap();
        assert_eq!(result.data, b"body");
        assert_eq!(serde_json::to_value(&result).unwrap()["data"], "Ym9keQ==");
        let other = NetworkBodyReadResult::new(
            "capture-one",
            reference,
            b"bodz".to_vec(),
            TrailProtocolVersion::CURRENT,
        )
        .unwrap_err();
        assert_eq!(other.code, TrailClientErrorCode::ProtocolMismatch);

        let wifi = NetworkCondition::preset(NetworkConditionProfile::Wifi).unwrap();
        assert_eq!((wifi.down_kbps, wifi.latency_milliseconds), (40_000, 2));
        assert_eq!(
            serde_json::to_string(&wifi).unwrap(),
            r#"{"profile":"wifi","downKbps":40000,"upKbps":40000,"latencyMs":2,"loss":0,"offline":false}"#
        );
        assert!(NetworkCondition::new(NetworkConditionProfile::Wifi, 1, 1, 1, 0.0, false).is_err());
        assert!(NetworkCondition::preset(NetworkConditionProfile::Custom).is_err());
        assert!(
            NetworkCondition::new(NetworkConditionProfile::Custom, 1, 0, 0, 0.0, true).is_err()
        );
    }

    #[test]
    fn har_export_must_be_a_json_document() {
        let export = |data: &str| {
            NetworkHARExportResult::new(
                "capture-one",
                data.as_bytes().to_vec(),
                TrailProtocolVersion::CURRENT,
            )
        };
        assert!(export(r#"{"log":{}}"#).is_ok());
        assert!(export("3").is_err());
        assert!(export("").is_err());
    }

    #[test]
    fn a_flow_body_reference_is_the_latest_event_of_the_asked_direction() {
        let (request, first, latest) = (reference('a'), reference('b'), reference('c'));
        let response = |flow: &str, at: &str, status, body: &NetworkBodyReference| {
            NetworkEvent::response(
                flow,
                at,
                None,
                status,
                None,
                Default::default(),
                summary(body),
            )
            .unwrap()
        };
        let backfill = NetworkEventBackfillResult::new(
            "traffic-one",
            vec![
                NetworkEvent::request(
                    "flow-1",
                    "2026-10-28T12:00:00Z",
                    None,
                    "POST",
                    "https://example.test/login",
                    Default::default(),
                    summary(&request),
                )
                .unwrap(),
                response("flow-1", "2026-10-28T12:00:01Z", 500, &first),
                response("flow-2", "2026-10-28T12:00:02Z", 200, &reference('d')),
                response("flow-1", "2026-10-28T12:00:03Z", 200, &latest),
            ],
            metadata(),
        )
        .unwrap();

        let of = |flow, direction| backfill.body_reference(flow, direction);
        assert_eq!(of("flow-1", NetworkBodyDirection::Request), Some(&request));
        assert_eq!(of("flow-1", NetworkBodyDirection::Response), Some(&latest));
        assert_eq!(of("flow-3", NetworkBodyDirection::Response), None);
    }

    #[test]
    fn backfill_and_condition_state_are_read_from_the_wire_and_checked() {
        let wire: api::NetworkEventBackfillResponse = serde_json::from_value(json!({
            "trafficId": "traffic-one",
            "events": [{
                "kind": "request", "flowId": "flow-1", "observedAt": "2026-10-28T12:00:00Z",
                "method": "GET", "url": "https://example.test/", "headers": {"Accept": ["a"]}
            }],
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let backfill = NetworkEventBackfillResult::try_from(wire.clone()).unwrap();
        assert_eq!(
            backfill.events[0].headers.as_ref().unwrap()["accept"],
            vec!["a".to_owned()]
        );

        let mut broken = wire;
        broken.events[0].method = None;
        let error = NetworkEventBackfillResult::try_from(broken).unwrap_err();
        assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
        assert_eq!(error.detail("field"), Some("networkBackfill"));

        let state: api::NetworkConditionStateResponse = serde_json::from_value(json!({
            "trafficId": " traffic", "generation": 1,
            "condition": {"profile": "4g", "downKbps": 12000, "upKbps": 12000,
                          "latencyMs": 50, "loss": 0.0, "offline": false},
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let error = NetworkConditionState::try_from(state).unwrap_err();
        assert_eq!(error.detail("field"), Some("networkCondition"));
    }
}
