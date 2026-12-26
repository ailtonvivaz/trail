use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use hmac::{Hmac, Mac};
use sha2::{Sha256, Sha512};

const TAG_LENGTH: usize = 8;

/// Matches a Bonjour `_apple-mobdev2._tcp` advertisement to a pair record without any lockdown
/// connection.
///
/// Mirrors MobileDevice's `AMDIsTXTRecordForUDID` and `idevice::mdns`: the phone advertises an
/// `identifier` and one or more `authTag` TXT values. An `authTag` is the first 8 bytes of
/// `HMAC<SHA256>(key, identifier)` where `key = HKDF<SHA512>(ikm: HostID, salt: empty, info: empty,
/// 32 bytes)` and `HostID` comes from this Mac's pair record. Only a host that holds the pair record
/// can compute it.
pub struct IosPairingAuthTag;

impl IosPairingAuthTag {
    /// True when any of `auth_tags` (base64 TXT values) is the tag of `identifier` for `host_id`.
    /// Values that are not base64 or do not decode to exactly 8 bytes are ignored.
    pub fn matches<S: AsRef<str>>(host_id: &str, identifier: &str, auth_tags: &[S]) -> bool {
        let expected = Self::derive(host_id, identifier);
        auth_tags.iter().any(|tag| {
            let trimmed = tag.as_ref().trim_matches([' ', '\t', '\r', '\n']);
            STANDARD.decode(trimmed).is_ok_and(|decoded| decoded.len() == TAG_LENGTH && decoded == expected)
        })
    }

    /// The 8-byte tag a phone with this pairing advertises for `identifier`.
    pub fn derive(host_id: &str, identifier: &str) -> Vec<u8> {
        // HKDF with an empty salt and info; one expand block covers the 32-byte key.
        let pseudo_random_key = hmac_sha512(&[0; 64], host_id.as_bytes());
        let block = hmac_sha512(&pseudo_random_key, &[1]);
        let mut code = <Hmac<Sha256> as Mac>::new_from_slice(&block[..32]).expect("HMAC takes a key of any length");
        code.update(identifier.as_bytes());
        code.finalize().into_bytes()[..TAG_LENGTH].to_vec()
    }
}

fn hmac_sha512(key: &[u8], data: &[u8]) -> Vec<u8> {
    let mut mac = <Hmac<Sha512> as Mac>::new_from_slice(key).expect("HMAC takes a key of any length");
    mac.update(data);
    mac.finalize().into_bytes().to_vec()
}
