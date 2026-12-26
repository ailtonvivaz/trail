//! Errors specific to the CoreDevice services.

use thiserror::Error;

/// Failures specific to talking to the device's CoreDevice services.
#[derive(Error, Debug)]
#[non_exhaustive]
pub enum CoreDeviceError {
    /// The device returned an error envelope instead of the expected output
    /// (typically a populated `CoreDevice.error` in the response). The string is
    /// the device's own error detail.
    #[error("device returned an error: {0}")]
    DeviceError(String),

    /// A field the response was required to contain was absent.
    #[error("device response missing required field `{0}`")]
    MissingField(&'static str),

    /// A field was present but had a type or shape we couldn't interpret.
    #[error("device response field `{0}` had an unexpected type or shape")]
    MalformedField(&'static str),

    /// An AVConference media negotiation blob (offer/answer) failed to encode or
    /// decode.
    #[error("media negotiation blob error: {0}")]
    Negotiation(String),

    /// A touchscreen report contained more contacts than the device supports.
    #[error("touchscreen report has {0} contacts; at most 5 are supported")]
    TooManyTouchscreenContacts(usize),

    /// A touchscreen contact identity was outside the supported range.
    #[error("touchscreen contact identity {0} is outside 0..5")]
    InvalidTouchscreenContactIdentity(u8),

    /// A touchscreen report used the same contact identity more than once.
    #[error("touchscreen contact identity {0} is duplicated")]
    DuplicateTouchscreenContactIdentity(u8),

    /// A multi-touch tap was requested without any contact positions.
    #[error("multi-touch tap requires at least one contact")]
    NoTouchscreenContacts,

    /// A caller-supplied argument was outside the range the device accepts.
    #[error("invalid argument: {0}")]
    InvalidArgument(&'static str),
}

impl CoreDeviceError {
    /// The device's error envelope (an encoded `NSError`) in its own words, with the domain and code
    /// of the error and of each one under it. An envelope of another shape is shown as it came.
    pub(super) fn refusal(envelope: &plist::Value) -> Self {
        let (mut sentences, mut codes) = (Vec::new(), Vec::new());
        let mut error = envelope.as_dictionary();
        while let Some(current) = error {
            let domain = current.get("domain").and_then(plist::Value::as_string);
            let code = current.get("code").and_then(plist::Value::as_signed_integer);
            if let (Some(domain), Some(code)) = (domain, code) {
                codes.push(format!("{domain} {code}"));
            }
            let info = current.get("userInfo").and_then(plist::Value::as_dictionary);
            for key in ["NSLocalizedDescription", "NSLocalizedFailureReason"] {
                let sentence = info.and_then(|info| info.get(key)?.as_string());
                if let Some(sentence) = sentence.filter(|sentence| !sentences.contains(sentence)) {
                    sentences.push(sentence);
                }
            }
            error = info.and_then(|info| info.get("NSUnderlyingError")?.as_dictionary());
        }
        Self::DeviceError(match (sentences.is_empty(), codes.is_empty()) {
            (_, true) => format!("{envelope:?}"),
            (true, false) => codes.join(", "),
            (false, false) => format!("{} ({})", sentences.join(" "), codes.join(", ")),
        })
    }

    pub fn sub_code(&self) -> i32 {
        match self {
            Self::DeviceError(_) => 1,
            Self::MissingField(_) => 2,
            Self::MalformedField(_) => 3,
            Self::Negotiation(_) => 4,
            Self::TooManyTouchscreenContacts(_) => 5,
            Self::InvalidTouchscreenContactIdentity(_) => 6,
            Self::DuplicateTouchscreenContactIdentity(_) => 7,
            Self::NoTouchscreenContacts => 8,
            Self::InvalidArgument(_) => 9,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::CoreDeviceError;

    fn dictionary<const N: usize>(entries: [(&str, plist::Value); N]) -> plist::Value {
        plist::Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_string(), value)).collect())
    }

    #[test]
    fn a_refusal_tells_the_devices_sentences_and_codes_without_its_encoded_bytes() {
        let cause = dictionary([
            ("domain", "NSOSStatusErrorDomain".into()),
            ("code", (-10814).into()),
            ("userInfo", dictionary([("_LSLine", 2008.into())])),
        ]);
        let info = dictionary([
            ("NSLocalizedDescription", "Failed to uninstall the app from the device.".into()),
            ("NSLocalizedFailureReason", "The requested application com.example.app is not installed.".into()),
            ("NSUnderlyingError", cause),
        ]);
        let envelope = dictionary([
            ("domain", "com.apple.dt.CoreDeviceError".into()),
            ("code", 3003.into()),
            ("userInfo", info),
            ("userInfoWithNSSecureCoding", plist::Value::Data(vec![98, 112])),
        ]);
        let CoreDeviceError::DeviceError(text) = CoreDeviceError::refusal(&envelope) else { panic!() };
        assert_eq!(
            text,
            "Failed to uninstall the app from the device. The requested application com.example.app is not \
             installed. (com.apple.dt.CoreDeviceError 3003, NSOSStatusErrorDomain -10814)"
        );
    }

    #[test]
    fn a_refusal_without_sentences_keeps_its_code_and_an_unknown_shape_is_shown_whole() {
        let bare = dictionary([("domain", "CoreDevice.ActionError".into()), ("code", 3.into())]);
        let text = CoreDeviceError::refusal(&bare).to_string();
        assert!(text.ends_with(": CoreDevice.ActionError 3"), "{text}");
        let unknown = CoreDeviceError::refusal(&"denied".into()).to_string();
        assert!(unknown.contains("denied"), "{unknown}");
    }
}
