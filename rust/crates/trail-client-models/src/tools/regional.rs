//! Language, region, time zone and time of a device.
//!
//! Validation, normalization and the effect of a change live in the daemon; a client reads them
//! back (a dry run) instead of computing them.

use serde::ser::SerializeStruct;
use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::{
    ResponseMetadata, Timestamp, TrailClientError, TrailClientErrorCode, TrailClientKind,
    TrailErrorDetail, invalid_output, wire_metadata,
};

crate::wire_enum! {
    RegionalPlatform {
        IosSimulator => "iOSSimulator",
        AndroidEmulator => "androidEmulator",
        AndroidDevice => "androidDevice",
        IosDevice => "iOSDevice",
    }
}

crate::wire_enum! {
    /// automatic: the Mac's clock (iOS) or network time (Android). statusBar (iOS): only the
    /// status bar shows the custom time. application (iOS): the app under test sees it. manual
    /// (Android): the device clock is set.
    RegionalTimeMode {
        Automatic => "automatic",
        StatusBar => "statusBar",
        Application => "application",
        Manual => "manual",
    }
}

impl RegionalTimeMode {
    pub fn uses_custom_time(&self) -> bool {
        *self != Self::Automatic
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalClock {
    pub mode: RegionalTimeMode,
    /// Present on every mode but automatic.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub custom_time: Option<Timestamp>,
}

impl RegionalClock {
    pub const AUTOMATIC: Self = Self {
        mode: RegionalTimeMode::Automatic,
        custom_time: None,
    };
}

/// `{"automatic": true}` or `{"identifier": "America/Sao_Paulo"}`, as on the wire.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Deserialize)]
#[serde(try_from = "TimeZoneSource")]
pub enum RegionalTimeZone {
    Automatic,
    /// IANA identifier ("America/Sao_Paulo").
    Identifier(String),
}

impl Serialize for RegionalTimeZone {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let mut object = serializer.serialize_struct("RegionalTimeZone", 1)?;
        match self {
            Self::Automatic => object.serialize_field("automatic", &true)?,
            Self::Identifier(identifier) => object.serialize_field("identifier", identifier)?,
        }
        object.end()
    }
}

#[derive(Deserialize)]
struct TimeZoneSource {
    automatic: Option<bool>,
    identifier: Option<String>,
}

impl TryFrom<TimeZoneSource> for RegionalTimeZone {
    type Error = &'static str;

    fn try_from(source: TimeZoneSource) -> Result<Self, Self::Error> {
        match (source.identifier, source.automatic) {
            (Some(identifier), _) => Ok(Self::Identifier(identifier)),
            (None, Some(true)) => Ok(Self::Automatic),
            (None, _) => Err("A time zone is either automatic or an IANA identifier."),
        }
    }
}

crate::wire_enum! {
    /// A part of the settings a change touches; the daemon's effect tables are lists of these.
    RegionalField {
        Languages => "languages",
        Region => "region",
        TimeZone => "timeZone",
        // A clock change to, from or within the application mode.
        ApplicationTime => "applicationTime",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalCapabilities {
    pub platform: RegionalPlatform,
    /// iOS keeps the region apart from the language; Android takes it from the first language.
    pub region_is_independent: bool,
    /// The time modes the device takes, automatic first.
    pub time_modes: Vec<RegionalTimeMode>,
    /// Fields whose change restarts the home screen.
    pub home_screen_restart_fields: Vec<RegionalField>,
    /// Fields whose change reopens the app under test.
    pub application_relaunch_fields: Vec<RegionalField>,
    /// What the device itself offers to choose from; `None` when it does not say (offer every
    /// value).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub supported: Option<RegionalSupport>,
    /// Fields the device shows but Trail cannot change.
    pub read_only_fields: Vec<RegionalField>,
}

/// What the device itself offers to choose from. A `None` list is one the platform does not
/// restrict; values keep the device's spelling (an iPhone lists `it`, not `it-IT`).
/// `language_regions` pairs a language with its script (`pt`, `zh-Hans`) with the regions it takes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalSupport {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub languages: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub regions: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub language_regions: Option<Vec<RegionalLanguageRegions>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zones: Option<Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalLanguageRegions {
    pub language: String,
    pub regions: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalSettings {
    /// BCP 47, in order of preference.
    pub languages: Vec<String>,
    /// ISO 3166-1.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    pub time_zone: RegionalTimeZone,
    /// The IANA zone in effect (the automatic one resolved).
    pub effective_time_zone: String,
    pub clock: RegionalClock,
    pub device_time: Timestamp,
    pub capabilities: RegionalCapabilities,
}

/// Only the fields set change, together.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalChanges {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub languages: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub region: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub time_zone: Option<RegionalTimeZone>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clock: Option<RegionalClock>,
}

impl RegionalChanges {
    pub fn is_empty(&self) -> bool {
        self.languages.is_none()
            && self.region.is_none()
            && self.time_zone.is_none()
            && self.clock.is_none()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RegionalEffect {
    /// iOS: SpringBoard restarts.
    pub restarts_home_screen: bool,
    /// The app under test reopens when it was open.
    pub relaunches_application: bool,
}

impl RegionalEffect {
    pub fn is_immediate(&self) -> bool {
        !self.restarts_home_screen && !self.relaunches_application
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalApplyReceipt {
    #[serde(rename = "restartedHomeScreen")]
    pub restarted_home_screen: bool,
    #[serde(
        rename = "relaunchedApplicationID",
        skip_serializing_if = "Option::is_none"
    )]
    pub relaunched_application_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalSettingsResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    pub settings: RegionalSettings,
    pub metadata: ResponseMetadata,
}

/// A change set applied, or only checked (dry run: no receipt, nothing changed).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RegionalChangeResult {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(rename = "sessionID")]
    pub session_id: String,
    pub generation: u64,
    /// Read back after applying; on a dry run, the device as it is.
    pub settings: RegionalSettings,
    /// What differed from the device (empty: nothing to do).
    pub pending: RegionalChanges,
    pub effect: RegionalEffect,
    /// Absent on a dry run.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub receipt: Option<RegionalApplyReceipt>,
    pub metadata: ResponseMetadata,
}

fn mismatch(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, message)
}

fn regional_generation(value: i64) -> Result<u64, TrailClientError> {
    u64::try_from(value)
        .ok()
        .filter(|generation| *generation > 0)
        .ok_or_else(|| mismatch("The daemon returned an invalid generation."))
}

fn instant(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

impl From<api::RegionalField> for RegionalField {
    fn from(source: api::RegionalField) -> Self {
        match source {
            api::RegionalField::Languages => Self::Languages,
            api::RegionalField::Region => Self::Region,
            api::RegionalField::TimeZone => Self::TimeZone,
            api::RegionalField::ApplicationTime => Self::ApplicationTime,
        }
    }
}

impl From<api::RegionalTimeMode> for RegionalTimeMode {
    fn from(source: api::RegionalTimeMode) -> Self {
        match source {
            api::RegionalTimeMode::Automatic => Self::Automatic,
            api::RegionalTimeMode::StatusBar => Self::StatusBar,
            api::RegionalTimeMode::Application => Self::Application,
            api::RegionalTimeMode::Manual => Self::Manual,
        }
    }
}

impl From<RegionalTimeMode> for api::RegionalTimeMode {
    fn from(source: RegionalTimeMode) -> Self {
        match source {
            RegionalTimeMode::Automatic => Self::Automatic,
            RegionalTimeMode::StatusBar => Self::StatusBar,
            RegionalTimeMode::Application => Self::Application,
            RegionalTimeMode::Manual => Self::Manual,
        }
    }
}

/// A platform this client does not know is an error: guessing one (the Android Emulator, say)
/// would show the wrong rules for the device.
impl TryFrom<api::RegionalPlatform> for RegionalPlatform {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalPlatform) -> Result<Self, Self::Error> {
        Self::from_raw(source.as_str()).ok_or_else(|| {
            mismatch("The daemon returned an unknown regional platform.")
                .with_details(vec![TrailErrorDetail::new("platform", source.as_str())])
        })
    }
}

impl TryFrom<api::RegionalTimeZone> for RegionalTimeZone {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalTimeZone) -> Result<Self, Self::Error> {
        if let Some(identifier) = source.identifier {
            return Ok(Self::Identifier(identifier));
        }
        if source.automatic != Some(true) {
            return Err(mismatch("The daemon returned a time zone with no value."));
        }
        Ok(Self::Automatic)
    }
}

impl From<&RegionalTimeZone> for api::RegionalTimeZone {
    fn from(source: &RegionalTimeZone) -> Self {
        match source {
            RegionalTimeZone::Automatic => Self {
                automatic: Some(true),
                identifier: None,
            },
            RegionalTimeZone::Identifier(identifier) => Self {
                automatic: None,
                identifier: Some(identifier.clone()),
            },
        }
    }
}

impl TryFrom<api::RegionalClock> for RegionalClock {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalClock) -> Result<Self, Self::Error> {
        Ok(Self {
            mode: source.mode.into(),
            custom_time: source
                .custom_time
                .map(|time| instant(&time, "regional.customTime"))
                .transpose()?,
        })
    }
}

impl From<api::RegionalSupport> for RegionalSupport {
    fn from(source: api::RegionalSupport) -> Self {
        Self {
            languages: source.languages,
            regions: source.regions,
            language_regions: source.language_regions.map(|pairs| {
                pairs
                    .into_iter()
                    .map(|pair| RegionalLanguageRegions {
                        language: pair.language,
                        regions: pair.regions,
                    })
                    .collect()
            }),
            time_zones: source.time_zones,
        }
    }
}

impl TryFrom<api::RegionalSettings> for RegionalSettings {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalSettings) -> Result<Self, Self::Error> {
        let capabilities = source.capabilities;
        let fields = |fields: Vec<api::RegionalField>| fields.into_iter().map(Into::into).collect();
        Ok(Self {
            languages: source.languages,
            region: source.region,
            time_zone: source.time_zone.try_into()?,
            effective_time_zone: source.effective_time_zone,
            clock: source.clock.try_into()?,
            device_time: instant(&source.device_time, "regional.deviceTime")?,
            capabilities: RegionalCapabilities {
                platform: capabilities.platform.try_into()?,
                region_is_independent: capabilities.region_is_independent,
                time_modes: capabilities
                    .time_modes
                    .into_iter()
                    .map(Into::into)
                    .collect(),
                home_screen_restart_fields: fields(capabilities.home_screen_restart_fields),
                application_relaunch_fields: fields(capabilities.application_relaunch_fields),
                supported: capabilities.supported.map(Into::into),
                read_only_fields: fields(capabilities.read_only_fields.unwrap_or_default()),
            },
        })
    }
}

impl TryFrom<api::RegionalChanges> for RegionalChanges {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalChanges) -> Result<Self, Self::Error> {
        Ok(Self {
            languages: source.languages,
            region: source.region,
            time_zone: source.time_zone.map(TryInto::try_into).transpose()?,
            clock: source.clock.map(TryInto::try_into).transpose()?,
        })
    }
}

impl From<&RegionalChanges> for api::RegionalChanges {
    fn from(source: &RegionalChanges) -> Self {
        Self {
            languages: source.languages.clone(),
            region: source.region.clone(),
            time_zone: source.time_zone.as_ref().map(Into::into),
            clock: source.clock.map(|clock| api::RegionalClock {
                mode: clock.mode.into(),
                custom_time: clock.custom_time.map(|time| time.to_string()),
            }),
        }
    }
}

impl RegionalChanges {
    /// The request that applies these changes together, or with `dry_run` only checks them.
    pub fn request(
        &self,
        device_id: &str,
        client_kind: TrailClientKind,
        client_instance_id: &str,
        relaunch_arguments: &[String],
        dry_run: bool,
    ) -> api::RegionalChangeRequest {
        api::RegionalChangeRequest {
            device_id: device_id.to_owned(),
            client_kind: super::desktop_parity::wire_client_kind(client_kind),
            client_instance_id: client_instance_id.to_owned(),
            changes: self.into(),
            relaunch_arguments: (!relaunch_arguments.is_empty())
                .then(|| relaunch_arguments.to_vec()),
            dry_run: dry_run.then_some(true),
        }
    }
}

/// The `regional` observation's payload and the answer to a read.
impl TryFrom<api::RegionalSettingsResponse> for RegionalSettingsResult {
    type Error = TrailClientError;

    fn try_from(source: api::RegionalSettingsResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: regional_generation(source.generation)?,
            settings: source.settings.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl RegionalChangeResult {
    /// The answer to a change request made with `dry_run`: it carries a receipt exactly when the
    /// changes were applied.
    pub fn from_wire(
        source: api::RegionalChangeResponse,
        dry_run: bool,
    ) -> Result<Self, TrailClientError> {
        if dry_run != source.receipt.is_none() {
            return Err(mismatch(
                "The daemon answered a different regional request (dry run or apply).",
            ));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: regional_generation(source.generation)?,
            settings: source.settings.try_into()?,
            pending: source.pending.try_into()?,
            effect: RegionalEffect {
                restarts_home_screen: source.effect.restarts_home_screen,
                relaunches_application: source.effect.relaunches_application,
            },
            receipt: source.receipt.map(|receipt| RegionalApplyReceipt {
                restarted_home_screen: receipt.restarted_home_screen,
                relaunched_application_id: receipt.relaunched_application_id,
            }),
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SETTINGS: &str = r#"{"languages":["pt-BR"],"region":"BR","timeZone":{"automatic":true},
        "effectiveTimeZone":"America/Sao_Paulo",
        "clock":{"mode":"statusBar","customTime":"2026-01-02T03:04:05Z"},
        "deviceTime":"2026-01-02T03:04:05Z",
        "capabilities":{"platform":"iOSSimulator","regionIsIndependent":true,
          "timeModes":["automatic","statusBar"],"homeScreenRestartFields":["languages"],
          "applicationRelaunchFields":["applicationTime"]}}"#;

    fn change(receipt: &str) -> api::RegionalChangeResponse {
        serde_json::from_str(&format!(
            r#"{{"deviceId":"d","sessionId":"s","generation":1,"settings":{SETTINGS},
                "pending":{{"timeZone":{{"identifier":"America/Sao_Paulo"}}}},
                "effect":{{"restartsHomeScreen":false,"relaunchesApplication":false}},{receipt}
                "metadata":{{"protocolVersion":{{"major":0,"minor":5}},"correlationId":"c"}}}}"#
        ))
        .unwrap()
    }

    #[test]
    fn a_dry_run_result_has_no_receipt_and_prints_the_client_keys() {
        let result = RegionalChangeResult::from_wire(change(""), true).unwrap();
        assert!(result.effect.is_immediate());
        let json = serde_json::to_value(&result).unwrap();
        assert_eq!(json["deviceID"], "d");
        assert_eq!(json["sessionID"], "s");
        assert!(json.get("receipt").is_none());
        assert_eq!(
            json["settings"]["timeZone"],
            serde_json::json!({"automatic": true})
        );
        assert_eq!(
            json["pending"],
            serde_json::json!({"timeZone": {"identifier": "America/Sao_Paulo"}})
        );
        assert_eq!(
            json["settings"]["clock"]["customTime"],
            "2026-01-02T03:04:05Z"
        );
        assert_eq!(
            json["settings"]["capabilities"]["readOnlyFields"],
            serde_json::json!([])
        );
        assert_eq!(
            serde_json::from_value::<RegionalChangeResult>(json).unwrap(),
            result
        );
    }

    #[test]
    fn an_answer_to_the_other_kind_of_request_is_a_mismatch() {
        let error = RegionalChangeResult::from_wire(change(""), false).unwrap_err();
        assert_eq!(error.code, TrailClientErrorCode::ProtocolMismatch);
        let receipt = r#""receipt":{"restartedHomeScreen":true},"#;
        assert!(RegionalChangeResult::from_wire(change(receipt), true).is_err());
        assert!(RegionalChangeResult::from_wire(change(receipt), false).is_ok());
    }

    #[test]
    fn a_time_zone_is_automatic_or_an_identifier() {
        assert!(serde_json::from_str::<RegionalTimeZone>(r#"{"automatic":false}"#).is_err());
        assert!(
            RegionalTimeZone::try_from(api::RegionalTimeZone {
                automatic: None,
                identifier: None,
            })
            .is_err()
        );
    }

    #[test]
    fn a_request_omits_what_is_not_asked() {
        let changes = RegionalChanges {
            region: Some("BR".to_owned()),
            ..RegionalChanges::default()
        };
        assert!(!changes.is_empty());
        let request = changes.request("d", TrailClientKind::Cli, "c", &[], false);
        assert_eq!(
            serde_json::to_value(&request).unwrap(),
            serde_json::json!({
                "deviceId": "d", "clientKind": "cli", "clientInstanceId": "c",
                "changes": {"region": "BR"}
            })
        );
    }
}
