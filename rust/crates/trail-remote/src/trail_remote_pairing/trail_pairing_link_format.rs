//! The two spellings of the Mac's pairing link, and the one rule that matters for both: the
//! one-time secret never travels in a place a server can see.
//!
//! - Universal link `https://gettrail.dev/pair#v=1&id=…&k=…`: every field sits in the URL
//!   **fragment**. A browser never sends the fragment to the server, so the secret stays out of
//!   the site's requests, Cloudflare's logs and the `Referer` of any link on the page.
//! - Own scheme `trail://pair?v=1&id=…&k=…` (older QR codes and links; still accepted).
//!
//! A universal link that carries a field in the path or in the query is refused, not read: the
//! person's browser already sent it to the server.

/// One `name=value` field of a pairing link; a field written without `=` has no value.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct PairingLinkItem {
    pub name: String,
    pub value: Option<String>,
}

impl PairingLinkItem {
    pub fn new(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self { name: name.into(), value: Some(value.into()) }
    }
}

/// The pairing link's spellings.
#[derive(Debug, Clone, Copy)]
pub struct TrailPairingLinkFormat;

impl TrailPairingLinkFormat {
    pub const UNIVERSAL_HOST: &'static str = "gettrail.dev";
    pub const UNIVERSAL_PATH: &'static str = "/pair";
    pub const OWN_SCHEME: &'static str = "trail";
    pub const OWN_HOST: &'static str = "pair";

    /// The link the daemon puts in the QR and behind "Copy Link".
    pub fn universal_url(items: &[PairingLinkItem]) -> String {
        format!("https://{}{}#{}", Self::UNIVERSAL_HOST, Self::UNIVERSAL_PATH, encoded_query(items))
    }

    /// True when `url` is a link this format reads: the QR scanners use it to skip other codes.
    pub fn is_pairing_link(url: &str) -> bool {
        Self::items(url).is_some()
    }

    /// The fields of a pairing link in either spelling, or `None` for anything else, including a
    /// universal link that does not keep every field in its fragment.
    pub fn items(url: &str) -> Option<Vec<PairingLinkItem>> {
        let components = UrlComponents::parse(url)?;
        match components.scheme.to_ascii_lowercase().as_str() {
            Self::OWN_SCHEME => {
                if components.host.as_deref() != Some(Self::OWN_HOST) {
                    return None;
                }
                components.query.map(query_items)
            }
            "https" => {
                let fragment = components.fragment.filter(|fragment| !fragment.is_empty())?;
                let host = components.host.map(|host| host.to_lowercase());
                let accepted = host.as_deref() == Some(Self::UNIVERSAL_HOST)
                    && components.port.is_none()
                    && components.user.is_none()
                    && components.password.is_none()
                    && components.path == Self::UNIVERSAL_PATH
                    && components.query.is_none();
                accepted.then(|| query_items(fragment))
            }
            _ => None,
        }
    }
}

/// The query of `items`: each name and value percent-encoded where a query does not allow the
/// character, and `&` and `=` always.
fn encoded_query(items: &[PairingLinkItem]) -> String {
    items
        .iter()
        .map(|item| match &item.value {
            Some(value) => format!("{}={}", percent_encoded(&item.name), percent_encoded(value)),
            None => percent_encoded(&item.name),
        })
        .collect::<Vec<_>>()
        .join("&")
}

fn percent_encoded(text: &str) -> String {
    let mut encoded = String::with_capacity(text.len());
    for byte in text.bytes() {
        if is_query_item_character(byte) {
            encoded.push(char::from(byte));
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// What a query item keeps as it is: the unreserved characters, the sub-delimiters other than
/// `&` and `=`, and `:`, `@`, `/` and `?`.
fn is_query_item_character(byte: u8) -> bool {
    byte.is_ascii_alphanumeric()
        || matches!(byte, b'-' | b'.' | b'_' | b'~' | b'!' | b'$' | b'\'' | b'(' | b')' | b'*' | b'+' | b',' | b';')
        || matches!(byte, b':' | b'@' | b'/' | b'?')
}

/// The items of a percent-encoded query: split at `&`, then at the first `=`, each part decoded.
/// An empty query has no items; an empty part between two `&` is an item with an empty name.
fn query_items(query: &str) -> Vec<PairingLinkItem> {
    if query.is_empty() {
        return Vec::new();
    }
    query
        .split('&')
        .map(|part| match part.split_once('=') {
            Some((name, value)) => {
                PairingLinkItem { name: percent_decoded(name).unwrap_or_default(), value: percent_decoded(value) }
            }
            None => PairingLinkItem { name: percent_decoded(part).unwrap_or_default(), value: None },
        })
        .collect()
}

/// `text` with its `%XX` sequences decoded; a `%` not followed by two hex digits stays as it is.
/// `None` when the bytes are not UTF-8.
fn percent_decoded(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let escaped = (bytes[index] == b'%')
            .then(|| bytes.get(index + 1..index + 3))
            .flatten()
            .and_then(|pair| Some((hex_value(pair[0])? << 4) | hex_value(pair[1])?));
        match escaped {
            Some(byte) => {
                decoded.push(byte);
                index += 3;
            }
            None => {
                decoded.push(bytes[index]);
                index += 1;
            }
        }
    }
    String::from_utf8(decoded).ok()
}

fn hex_value(character: u8) -> Option<u8> {
    match character {
        b'0'..=b'9' => Some(character - b'0'),
        b'a'..=b'f' => Some(character - b'a' + 10),
        b'A'..=b'F' => Some(character - b'A' + 10),
        _ => None,
    }
}

/// The parts of a URL the format reads. Host, user, password and path are decoded; the query and
/// the fragment stay encoded.
struct UrlComponents<'a> {
    scheme: &'a str,
    user: Option<String>,
    password: Option<String>,
    host: Option<String>,
    port: Option<u64>,
    path: String,
    query: Option<&'a str>,
    fragment: Option<&'a str>,
}

impl<'a> UrlComponents<'a> {
    fn parse(text: &'a str) -> Option<Self> {
        let (scheme, rest) = text.split_once(':')?;
        let mut scheme_characters = scheme.bytes();
        if !scheme_characters.next()?.is_ascii_alphabetic()
            || !scheme_characters.all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'-' | b'.'))
        {
            return None;
        }
        let (rest, fragment) = match rest.split_once('#') {
            Some((before, fragment)) => (before, Some(fragment)),
            None => (rest, None),
        };
        let (hierarchy, query) = match rest.split_once('?') {
            Some((before, query)) => (before, Some(query)),
            None => (rest, None),
        };
        let mut components = Self {
            scheme,
            user: None,
            password: None,
            host: None,
            port: None,
            path: String::new(),
            query,
            fragment,
        };
        let path = match hierarchy.strip_prefix("//") {
            Some(after) => {
                let end = after.find('/').unwrap_or(after.len());
                components.read_authority(&after[..end])?;
                &after[end..]
            }
            None => hierarchy,
        };
        components.path = percent_decoded(path)?;
        Some(components)
    }

    fn read_authority(&mut self, authority: &str) -> Option<()> {
        let host_and_port = match authority.rsplit_once('@') {
            Some((user_information, host_and_port)) => {
                match user_information.split_once(':') {
                    Some((user, password)) => {
                        self.user = Some(percent_decoded(user)?);
                        self.password = Some(percent_decoded(password)?);
                    }
                    None => self.user = Some(percent_decoded(user_information)?),
                }
                host_and_port
            }
            None => authority,
        };
        let (host, port) = if let Some(literal) = host_and_port.strip_prefix('[') {
            let (address, after) = literal.split_once(']')?;
            let port = match after {
                "" => None,
                _ => Some(after.strip_prefix(':')?),
            };
            (format!("[{address}]"), port)
        } else {
            match host_and_port.rsplit_once(':') {
                Some((host, port)) => (percent_decoded(host)?, Some(port)),
                None => (percent_decoded(host_and_port)?, None),
            }
        };
        self.port = match port {
            None | Some("") => None,
            Some(digits) if digits.bytes().all(|byte| byte.is_ascii_digit()) => Some(digits.parse().ok()?),
            Some(_) => return None,
        };
        self.host = Some(host);
        Some(())
    }
}
