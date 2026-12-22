//! The JSON of `trail_idevice_lockdown_regional_json` / `…_regional_set_json`. A lockdown failure is
//! told as the service failure the tool errors already know: an untrusted or locked device refused,
//! a lost one is unavailable.

use serde::Deserialize;
use trail_logging::{Area, LogValue, Logger};

use crate::{IosDeviceRegionalValues, IosDeviceServiceFailure};

static LOG: Logger = Logger::new(Area::Ios, "device-regional-json");

#[derive(Deserialize)]
struct Envelope {
    ok: bool,
    values: Option<Values>,
    error: Option<Failure>,
}

#[derive(Deserialize)]
struct Values {
    #[serde(rename = "Language")]
    language: Option<String>,
    #[serde(rename = "Locale")]
    locale: Option<String>,
    #[serde(rename = "TimeZone")]
    time_zone: Option<String>,
    #[serde(rename = "SupportedLocales")]
    supported_locales: Option<Vec<String>>,
    #[serde(rename = "SupportedLanguages")]
    supported_languages: Option<Vec<String>>,
    issues: Option<Vec<String>>,
}

#[derive(Deserialize)]
struct Failure {
    kind: String,
    message: String,
}

pub struct IosDeviceRegionalJson;

impl IosDeviceRegionalJson {
    pub fn decode_values(data: &[u8]) -> Result<IosDeviceRegionalValues, IosDeviceServiceFailure> {
        let envelope = Self::decode(data)?;
        let values = envelope
            .values
            .ok_or_else(|| IosDeviceServiceFailure::Unavailable("The regional reply carried no values.".into()))?;
        // A key the device did not answer is `None` above; why is told here, never dropped.
        for issue in values.issues.iter().flatten() {
            LOG.debug("The iPhone did not answer a regional key", &[("cause", LogValue::private(issue))]);
        }
        Ok(IosDeviceRegionalValues {
            language: values.language,
            locale: values.locale,
            time_zone: values.time_zone,
            supported_locales: values.supported_locales,
            supported_languages: values.supported_languages,
        })
    }

    pub fn decode_ack(data: &[u8]) -> Result<(), IosDeviceServiceFailure> {
        Self::decode(data).map(|_| ())
    }

    fn decode(data: &[u8]) -> Result<Envelope, IosDeviceServiceFailure> {
        let envelope: Envelope = serde_json::from_slice(data)
            .map_err(|_| IosDeviceServiceFailure::Unavailable("The regional reply was not understood.".into()))?;
        if envelope.ok {
            return Ok(envelope);
        }
        let (kind, message) = match envelope.error {
            Some(error) => (Some(error.kind), error.message),
            None => (None, "The regional reply carried no values.".to_owned()),
        };
        Err(match kind.as_deref() {
            Some("untrusted" | "locked" | "refused") => IosDeviceServiceFailure::Refused(message),
            _ => IosDeviceServiceFailure::Unavailable(message),
        })
    }
}
