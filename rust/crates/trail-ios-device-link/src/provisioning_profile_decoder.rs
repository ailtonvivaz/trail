use std::fmt;
use std::time::SystemTime;

use security_framework::cms::CMSDecoder;

use crate::provisioning_profile::ProvisioningProfile;

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum ProvisioningProfileDecodingError {
    /// Not a CMS envelope and not a property list.
    NotAProfile(String),
    /// The plist lacks a field every profile has.
    MissingField(&'static str),
}

impl fmt::Display for ProvisioningProfileDecodingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotAProfile(cause) => write!(f, "not a provisioning profile: {cause}"),
            Self::MissingField(field) => write!(f, "provisioning profile without {field}"),
        }
    }
}

impl std::error::Error for ProvisioningProfileDecodingError {}

/// Decodes a `.mobileprovision`: a CMS (PKCS#7) envelope around an XML plist. The signature is not
/// validated (Trail only reads it; the device and `installd` are the authority). A bare plist is also
/// accepted, which is what fixtures use.
pub struct ProvisioningProfileDecoder;

impl ProvisioningProfileDecoder {
    pub fn decode(data: &[u8]) -> Result<ProvisioningProfile, ProvisioningProfileDecodingError> {
        let plist = Self::plist_data(data)?;
        let object = plist::Value::from_reader(std::io::Cursor::new(plist))
            .map_err(|error| ProvisioningProfileDecodingError::NotAProfile(format!("plist: {error}")))?;
        let root = object
            .as_dictionary()
            .ok_or_else(|| ProvisioningProfileDecodingError::NotAProfile("root is not a dictionary".to_owned()))?;
        let date = |key: &str| root.get(key).and_then(plist::Value::as_date).map(SystemTime::from);
        let text = |key: &str| root.get(key).and_then(plist::Value::as_string).map(str::to_owned);
        let strings = |key: &str| {
            root.get(key)?
                .as_array()?
                .iter()
                .map(|value| value.as_string().map(str::to_owned))
                .collect::<Option<Vec<_>>>()
        };
        let expiration =
            date("ExpirationDate").ok_or(ProvisioningProfileDecodingError::MissingField("ExpirationDate"))?;
        let uuid = text("UUID").ok_or(ProvisioningProfileDecodingError::MissingField("UUID"))?;
        let entitlements = root.get("Entitlements").and_then(plist::Value::as_dictionary);
        Ok(ProvisioningProfile {
            name: text("Name").unwrap_or_default(),
            uuid,
            team_identifier: strings("TeamIdentifier").and_then(|teams| teams.into_iter().next()),
            application_identifier: entitlements
                .and_then(|entitlements| entitlements.get("application-identifier"))
                .and_then(plist::Value::as_string)
                .map(str::to_owned),
            creation_date: date("CreationDate"),
            expiration_date: expiration,
            provisioned_devices: strings("ProvisionedDevices"),
            provisions_all_devices: root
                .get("ProvisionsAllDevices")
                .and_then(plist::Value::as_boolean)
                .unwrap_or(false),
            get_task_allow: entitlements
                .and_then(|entitlements| entitlements.get("get-task-allow"))
                .and_then(plist::Value::as_boolean)
                .unwrap_or(false),
        })
    }

    /// The plist bytes inside the CMS envelope, or `data` itself when it already is a plist.
    fn plist_data(data: &[u8]) -> Result<Vec<u8>, ProvisioningProfileDecodingError> {
        if looks_like_plist(data) {
            return Ok(data.to_vec());
        }
        let not_a_profile = |cause: String| ProvisioningProfileDecodingError::NotAProfile(cause);
        let decoder = CMSDecoder::create().map_err(|_| not_a_profile("CMSDecoderCreate failed".to_owned()))?;
        decoder.update_message(data).map_err(|error| not_a_profile(format!("CMS update status {}", error.code())))?;
        decoder.finalize_message().map_err(|error| not_a_profile(format!("CMS finalize status {}", error.code())))?;
        match decoder.get_content() {
            Ok(content) if !content.is_empty() => Ok(content),
            _ => Err(not_a_profile("CMS has no content".to_owned())),
        }
    }
}

fn looks_like_plist(data: &[u8]) -> bool {
    let head = &data[..data.len().min(64)];
    if head.starts_with(b"bplist") {
        return true;
    }
    std::str::from_utf8(head).is_ok_and(|text| {
        let trimmed = text.trim_start();
        trimmed.starts_with("<?xml") || trimmed.starts_with("<plist")
    })
}
