//! Named, application-scoped URLs that Trail keeps.

use std::collections::HashSet;
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::dates;
use crate::text::{is_blank_scalar, is_control_scalar, trimmed};

pub struct SavedDeepLinkLimits;

impl SavedDeepLinkLimits {
    pub const MAXIMUM_APPLICATION_ID_BYTE_COUNT: usize = 300;
    pub const MAXIMUM_ID_BYTE_COUNT: usize = 64;
    // The default display name is the URL itself, so every otherwise-valid URL must also fit here.
    pub const MAXIMUM_NAME_BYTE_COUNT: usize = 4_096;
    pub const MAXIMUM_URL_BYTE_COUNT: usize = 4_096;
}

/// One named, application-scoped URL. `url` is the absolute, encoded string every consumer
/// executes exactly as validated (`absolute_url_string`).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "LinkFields", into = "LinkFields")]
#[non_exhaustive]
pub struct SavedDeepLink {
    pub id: String,
    pub application_id: String,
    pub name: String,
    pub url: String,
    pub created_at: SystemTime,
}

#[derive(Serialize, Deserialize)]
struct LinkFields {
    id: String,
    #[serde(rename = "applicationId")]
    application_id: String,
    name: String,
    url: String,
    #[serde(rename = "createdAt", with = "dates::required")]
    created_at: SystemTime,
}

impl TryFrom<LinkFields> for SavedDeepLink {
    type Error = TrailError;

    fn try_from(fields: LinkFields) -> TrailResult<Self> {
        let url = absolute_url_string(&fields.url).ok_or_else(|| SavedDeepLinkContract::invalid("url"))?;
        Self::new(fields.id, fields.application_id, fields.name, url, fields.created_at)
    }
}

impl From<SavedDeepLink> for LinkFields {
    fn from(link: SavedDeepLink) -> Self {
        Self {
            id: link.id,
            application_id: link.application_id,
            name: link.name,
            url: link.url,
            created_at: link.created_at,
        }
    }
}

impl SavedDeepLink {
    pub fn new(
        id: impl Into<String>,
        application_id: impl Into<String>,
        name: impl Into<String>,
        url: impl Into<String>,
        created_at: SystemTime,
    ) -> TrailResult<Self> {
        let (id, application_id) = (id.into(), application_id.into());
        let (name, url) = (name.into(), url.into());
        SavedDeepLinkContract::validate_application_id(&application_id)?;
        SavedDeepLinkContract::validate_id(&id)?;
        SavedDeepLinkContract::validate_name(&name)?;
        SavedDeepLinkContract::validate_url(&url)?;
        Ok(Self { id, application_id, name, url, created_at })
    }
}

/// Snapshot of the authoritative saved-link library for exactly one application.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "CollectionFields")]
#[non_exhaustive]
pub struct SavedDeepLinkCollection {
    #[serde(rename = "applicationId")]
    pub application_id: String,
    /// Newest saved item first. Equal timestamps retain the authoritative store order.
    pub links: Vec<SavedDeepLink>,
}

#[derive(Deserialize)]
struct CollectionFields {
    #[serde(rename = "applicationId")]
    application_id: String,
    links: Vec<SavedDeepLink>,
}

impl TryFrom<CollectionFields> for SavedDeepLinkCollection {
    type Error = TrailError;

    fn try_from(fields: CollectionFields) -> TrailResult<Self> {
        Self::new(fields.application_id, fields.links)
    }
}

impl SavedDeepLinkCollection {
    pub fn new(application_id: impl Into<String>, links: Vec<SavedDeepLink>) -> TrailResult<Self> {
        let application_id = application_id.into();
        SavedDeepLinkContract::validate_application_id(&application_id)?;
        let mut seen = HashSet::new();
        for link in &links {
            if link.application_id != application_id {
                return Err(SavedDeepLinkContract::invalid("links.applicationId"));
            }
            if !seen.insert(link.id.as_str()) {
                return Err(SavedDeepLinkContract::invalid("links.id"));
            }
        }
        Ok(Self { application_id, links })
    }
}

pub struct SavedDeepLinkContract;

impl SavedDeepLinkContract {
    pub fn validate_application_id(value: &str) -> TrailResult<()> {
        let valid = Self::canonical(value, SavedDeepLinkLimits::MAXIMUM_APPLICATION_ID_BYTE_COUNT)
            && !value.chars().any(|c| is_blank_scalar(c) || is_control_scalar(c));
        Self::require(valid, "applicationId")
    }

    pub fn validate_id(value: &str) -> TrailResult<()> {
        let valid = Self::canonical(value, SavedDeepLinkLimits::MAXIMUM_ID_BYTE_COUNT)
            && value.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
        Self::require(valid, "id")
    }

    pub fn validate_name(value: &str) -> TrailResult<()> {
        let valid = Self::canonical(value, SavedDeepLinkLimits::MAXIMUM_NAME_BYTE_COUNT)
            && !value.chars().any(is_control_scalar);
        Self::require(valid, "name")
    }

    pub fn validate_url(value: &str) -> TrailResult<()> {
        let valid = Self::canonical(value, SavedDeepLinkLimits::MAXIMUM_URL_BYTE_COUNT)
            && value.split_once(':').is_some_and(|(scheme, _)| Self::valid_scheme(scheme))
            && !value.chars().any(|c| is_blank_scalar(c) || is_control_scalar(c));
        Self::require(valid, "url")
    }

    pub fn invalid(field: &str) -> TrailError {
        TrailError::new(TrailErrorCode::InvalidArgument, "The saved deep link is invalid.").detail("field", field)
    }

    fn require(valid: bool, field: &str) -> TrailResult<()> {
        if valid { Ok(()) } else { Err(Self::invalid(field)) }
    }

    fn canonical(value: &str, maximum_byte_count: usize) -> bool {
        !value.is_empty() && value == trimmed(value) && value.len() <= maximum_byte_count
    }

    fn valid_scheme(value: &str) -> bool {
        let mut characters = value.chars();
        characters.next().is_some_and(char::is_alphabetic)
            && characters.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
    }
}

/// [`absolute_url_string`] of a text that also names its scheme; `None` for a relative one.
pub fn url_string_with_scheme(text: &str) -> Option<String> {
    absolute_url_string(text)
        .filter(|url| url.find([':', '/', '?', '#']).is_some_and(|index| index > 0 && url[index..].starts_with(':')))
}

/// The absolute string of a URL typed by a person, percent-encoding what a URL cannot carry, or
/// `None` when the text is not a URL at all (a bad scheme, a space in the host, a port that is not
/// a number). When anything needs encoding, every `%` is encoded too.
pub fn absolute_url_string(text: &str) -> Option<String> {
    if text.is_empty() {
        return None;
    }
    let delimiter = text.find([':', '/', '?', '#']);
    let (scheme, rest) = match delimiter {
        Some(index) if text[index..].starts_with(':') => (Some(&text[..index]), &text[index + 1..]),
        _ => (None, text),
    };
    if let Some(scheme) = scheme
        && !(scheme.is_empty() || SavedDeepLinkContract::valid_scheme(scheme))
    {
        return None;
    }
    let (authority, tail) = match rest.strip_prefix("//") {
        Some(after) => {
            let end = after.find(['/', '?', '#']).unwrap_or(after.len());
            (Some(&after[..end]), &after[end..])
        }
        None => (None, rest),
    };

    let encodes = needs_encoding(authority, tail);
    let mut result = String::new();
    if let Some(scheme) = scheme {
        result.push_str(scheme);
        result.push(':');
    }
    if let Some(authority) = authority {
        result.push_str("//");
        push_authority(&mut result, authority, encodes)?;
    }
    let (before_fragment, fragment) = match tail.split_once('#') {
        Some((before, fragment)) => (before, Some(fragment)),
        None => (tail, None),
    };
    let (path, query) = match before_fragment.split_once('?') {
        Some((path, query)) => (path, Some(query)),
        None => (before_fragment, None),
    };
    push_encoded(&mut result, path, encodes, is_path_character);
    if let Some(query) = query {
        result.push('?');
        push_encoded(&mut result, query, encodes, is_query_character);
    }
    if let Some(fragment) = fragment {
        result.push('#');
        push_encoded(&mut result, fragment, encodes, is_query_character);
    }
    Some(result)
}

fn is_path_character(c: char) -> bool {
    c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=:@/".contains(c)
}

fn is_query_character(c: char) -> bool {
    is_path_character(c) || c == '?'
}

/// Whether any character, or a `%` that does not start an escape, forces the URL to be encoded.
fn needs_encoding(authority: Option<&str>, tail: &str) -> bool {
    let mut fragments = tail.split('#');
    let first = fragments.next().unwrap_or_default();
    let fragment = fragments.next();
    let extra_hash = fragments.next().is_some();
    let authority_needs = authority.is_some_and(|a| a.matches('@').count() > 1 || broken_escape(a));
    let (path, query) = first.split_once('?').unwrap_or((first, ""));
    authority_needs
        || extra_hash
        || broken_escape(tail)
        || path.chars().any(|c| c != '%' && !is_path_character(c))
        || query.chars().chain(fragment.unwrap_or_default().chars()).any(|c| c != '%' && !is_query_character(c))
}

fn broken_escape(text: &str) -> bool {
    let bytes = text.as_bytes();
    bytes.iter().enumerate().any(|(index, &byte)| {
        byte == b'%' && !bytes.get(index + 1..index + 3).is_some_and(|pair| pair.iter().all(u8::is_ascii_hexdigit))
    })
}

fn push_encoded(out: &mut String, text: &str, encodes: bool, allowed: fn(char) -> bool) {
    for c in text.chars() {
        if allowed(c) || (c == '%' && !encodes) {
            out.push(c);
        } else {
            let mut buffer = [0; 4];
            for byte in c.encode_utf8(&mut buffer).bytes() {
                out.push_str(&format!("%{byte:02X}"));
            }
        }
    }
}

/// `user@host:port`. A host cannot hold blanks or controls, a port is digits, only the last `@`
/// separates, and a host beyond ASCII is written in Punycode.
fn push_authority(out: &mut String, authority: &str, encodes: bool) -> Option<()> {
    let (user, host_port) = match authority.rsplit_once('@') {
        Some((user, host_port)) => (Some(user), host_port),
        None => (None, authority),
    };
    let (host, port) = if host_port.starts_with('[') {
        let end = host_port.find(']')?;
        let after = &host_port[end + 1..];
        let port = match after.strip_prefix(':') {
            Some(port) => Some(port),
            None if after.is_empty() => None,
            None => return None,
        };
        (&host_port[..=end], port)
    } else {
        match host_port.split_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (host_port, None),
        }
    };
    if port.is_some_and(|port| !port.bytes().all(|b| b.is_ascii_digit()))
        || host.chars().any(|c| is_blank_scalar(c) || is_control_scalar(c))
    {
        return None;
    }
    if let Some(user) = user {
        push_encoded(out, user, encodes, |c| c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=:".contains(c));
        out.push('@');
    }
    if host.is_ascii() {
        push_encoded(out, host, encodes, |c| c.is_ascii_alphanumeric() || "-._~!$&'()*+,;=:[]".contains(c));
    } else {
        for (index, label) in host.split('.').enumerate() {
            if index > 0 {
                out.push('.');
            }
            if label.is_ascii() {
                out.push_str(label);
            } else {
                out.push_str("xn--");
                out.push_str(&punycode(&label.to_lowercase())?);
            }
        }
    }
    if let Some(port) = port {
        out.push(':');
        out.push_str(port);
    }
    Some(())
}

/// RFC 3492 encoding of one host label.
fn punycode(label: &str) -> Option<String> {
    const BASE: u32 = 36;
    const T_MIN: u32 = 1;
    const T_MAX: u32 = 26;
    let digit = |value: u32| -> char {
        let byte = if value < 26 { b'a' + value as u8 } else { b'0' + (value - 26) as u8 };
        char::from(byte)
    };
    let code_points: Vec<u32> = label.chars().map(u32::from).collect();
    let mut output: String = label.chars().filter(char::is_ascii).collect();
    let basic = u32::try_from(output.len()).ok()?;
    if basic > 0 {
        output.push('-');
    }
    let (mut n, mut delta, mut bias, mut handled) = (128u32, 0u32, 72u32, basic);
    while (handled as usize) < code_points.len() {
        let next = code_points.iter().copied().filter(|&c| c >= n).min()?;
        delta = delta.checked_add((next - n).checked_mul(handled + 1)?)?;
        n = next;
        for &code_point in &code_points {
            if code_point < n {
                delta = delta.checked_add(1)?;
            }
            if code_point == n {
                let mut q = delta;
                let mut k = BASE;
                loop {
                    let t = k.saturating_sub(bias).clamp(T_MIN, T_MAX);
                    if q < t {
                        break;
                    }
                    output.push(digit(t + (q - t) % (BASE - t)));
                    q = (q - t) / (BASE - t);
                    k += BASE;
                }
                output.push(digit(q));
                delta /= if handled == basic { 700 } else { 2 };
                delta += delta / (handled + 1);
                let mut k = 0;
                while delta > ((BASE - T_MIN) * T_MAX) / 2 {
                    delta /= BASE - T_MIN;
                    k += BASE;
                }
                bias = k + (BASE - T_MIN + 1) * delta / (delta + 38);
                delta = 0;
                handled += 1;
            }
        }
        delta = delta.checked_add(1)?;
        n += 1;
    }
    Some(output)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_url_with_a_scheme_is_told_from_a_relative_one() {
        assert_eq!(url_string_with_scheme("exampleapp://home?a=1").as_deref(), Some("exampleapp://home?a=1"));
        assert_eq!(url_string_with_scheme("tel:5550100").as_deref(), Some("tel:5550100"));
        assert_eq!(url_string_with_scheme("exampleapp://a b"), None);
        for relative in ["", "home", "/home", "home/a:b", "?a=b:c", ":home", "#a:b"] {
            assert_eq!(url_string_with_scheme(relative), None, "{relative}");
        }
    }
}
