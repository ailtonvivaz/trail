//! The parts of a URL the way a URL reader on the person's side splits it (RFC 3986), including
//! its leniency: a character not allowed in the path or the query is percent-encoded, and a
//! component holding a malformed `%` escape has every `%` in it encoded. A host with a space, a
//! port that is not a number or an unclosed IPv6 literal make the whole string unreadable.

/// The components of one URL string.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct UrlComponents {
    pub(crate) scheme: Option<String>,
    /// Percent-decoded. An IPv6 literal keeps its brackets.
    pub(crate) host: Option<String>,
    pub(crate) port: Option<u64>,
    pub(crate) percent_encoded_path: String,
    pub(crate) percent_encoded_query: Option<String>,
}

/// One `name=value` pair of a query. A pair without `=` has no value.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct QueryItem {
    pub(crate) name: String,
    pub(crate) value: Option<String>,
}

impl UrlComponents {
    pub(crate) fn parse(text: &str) -> Option<Self> {
        let (scheme, rest) = split_scheme(text);
        let (before_fragment, _fragment) = match rest.find('#') {
            Some(index) => (&rest[..index], Some(&rest[index + 1..])),
            None => (rest, None),
        };
        let (before_query, query) = match before_fragment.find('?') {
            Some(index) => (&before_fragment[..index], Some(&before_fragment[index + 1..])),
            None => (before_fragment, None),
        };
        let (authority, path) = match before_query.strip_prefix("//") {
            Some(after) => match after.find('/') {
                Some(index) => (Some(&after[..index]), &after[index..]),
                None => (Some(after), ""),
            },
            None => (None, before_query),
        };
        let (host, port) = match authority {
            Some(authority) => {
                let (host, port) = parse_authority(authority)?;
                (Some(host), port)
            }
            None => (None, None),
        };
        Some(Self {
            scheme: scheme.map(str::to_owned),
            host,
            port,
            percent_encoded_path: lenient_encoded(path, is_path_character),
            percent_encoded_query: query.map(|query| lenient_encoded(query, is_query_character)),
        })
    }

    /// The path percent-decoded; empty when the decoded bytes are not UTF-8.
    pub(crate) fn path(&self) -> String {
        removing_percent_encoding(&self.percent_encoded_path).unwrap_or_default()
    }

    /// The query split on `&`, each piece on its first `=`, both sides percent-decoded. A value
    /// that does not decode is absent.
    pub(crate) fn query_items(&self) -> Option<Vec<QueryItem>> {
        let query = self.percent_encoded_query.as_deref()?;
        if query.is_empty() {
            return Some(Vec::new());
        }
        Some(
            query
                .split('&')
                .map(|piece| match piece.split_once('=') {
                    Some((name, value)) => QueryItem {
                        name: removing_percent_encoding(name).unwrap_or_default(),
                        value: removing_percent_encoding(value),
                    },
                    None => QueryItem { name: removing_percent_encoding(piece).unwrap_or_default(), value: None },
                })
                .collect(),
        )
    }
}

/// Decodes `%XX` escapes; `None` when an escape is malformed or the bytes are not UTF-8.
pub(crate) fn removing_percent_encoding(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            let high = bytes.get(index + 1).copied().and_then(hex_value)?;
            let low = bytes.get(index + 2).copied().and_then(hex_value)?;
            decoded.push(high << 4 | low);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(decoded).ok()
}

fn split_scheme(text: &str) -> (Option<&str>, &str) {
    let Some(colon) = text.find(':') else { return (None, text) };
    let candidate = &text[..colon];
    let mut characters = candidate.chars();
    let valid = characters.next().is_some_and(|first| first.is_ascii_alphabetic())
        && characters.all(|character| character.is_ascii_alphanumeric() || matches!(character, '+' | '-' | '.'));
    if valid { (Some(candidate), &text[colon + 1..]) } else { (None, text) }
}

fn parse_authority(authority: &str) -> Option<(String, Option<u64>)> {
    let host_and_port = match authority.rfind('@') {
        Some(index) => &authority[index + 1..],
        None => authority,
    };
    let (host, port) = if host_and_port.starts_with('[') {
        let closing = host_and_port.find(']')?;
        let host = &host_and_port[..=closing];
        let suffix = &host_and_port[closing + 1..];
        let port = match suffix {
            "" => None,
            _ => Some(suffix.strip_prefix(':')?),
        };
        (host.to_owned(), port)
    } else {
        match host_and_port.split_once(':') {
            Some((host, port)) => (host.to_owned(), Some(port)),
            None => (host_and_port.to_owned(), None),
        }
    };
    if host
        .chars()
        .any(|character| character.is_whitespace() || character.is_control() || "<>\"{}|\\^`".contains(character))
    {
        return None;
    }
    let port = match port {
        None | Some("") => None,
        Some(digits) if digits.bytes().all(|byte| byte.is_ascii_digit()) => Some(digits.parse::<u64>().ok()?),
        Some(_) => return None,
    };
    let host = if host.starts_with('[') { host } else { removing_percent_encoding(&host)? };
    let host = if host.is_ascii() { host } else { host.to_lowercase() };
    Some((host, port))
}

fn is_unreserved(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~')
}

fn is_sub_delimiter(byte: u8) -> bool {
    matches!(byte, b'!' | b'$' | b'&' | b'\'' | b'(' | b')' | b'*' | b'+' | b',' | b';' | b'=')
}

fn is_path_character(byte: u8) -> bool {
    is_unreserved(byte) || is_sub_delimiter(byte) || matches!(byte, b':' | b'@' | b'/')
}

fn is_query_character(byte: u8) -> bool {
    is_path_character(byte) || byte == b'?'
}

/// `component` with every byte `allowed` rejects percent-encoded. When any `%` in it starts a
/// malformed escape, every `%` is encoded too.
fn lenient_encoded(component: &str, allowed: fn(u8) -> bool) -> String {
    let bytes = component.as_bytes();
    let escapes_valid = bytes.iter().enumerate().all(|(index, byte)| {
        *byte != b'%'
            || (bytes.get(index + 1).copied().and_then(hex_value).is_some()
                && bytes.get(index + 2).copied().and_then(hex_value).is_some())
    });
    let mut encoded = String::with_capacity(component.len());
    for byte in bytes {
        if allowed(*byte) || (*byte == b'%' && escapes_valid) {
            encoded.push(char::from(*byte));
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn items(url: &str) -> Vec<(String, Option<String>)> {
        UrlComponents::parse(url)
            .unwrap()
            .query_items()
            .unwrap()
            .into_iter()
            .map(|item| (item.name, item.value))
            .collect()
    }

    #[test]
    fn splits_scheme_host_port_path_and_query() {
        let components =
            UrlComponents::parse(concat!("https://user:password", "@", "Api.Example.com:8443/v2/orders?x=1#top"))
                .unwrap();
        assert_eq!(components.scheme.as_deref(), Some("https"));
        assert_eq!(components.host.as_deref(), Some("Api.Example.com"));
        assert_eq!(components.port, Some(8443));
        assert_eq!(components.percent_encoded_path, "/v2/orders");
        assert_eq!(components.percent_encoded_query.as_deref(), Some("x=1"));

        let bare = UrlComponents::parse("http://127.0.0.1:8080").unwrap();
        assert_eq!((bare.percent_encoded_path.as_str(), bare.percent_encoded_query.as_deref()), ("", None));
        assert_eq!(UrlComponents::parse("https://[::1]:8443/x").unwrap().host.as_deref(), Some("[::1]"));
        assert_eq!(UrlComponents::parse("https://ex%41mple.test/").unwrap().host.as_deref(), Some("exAmple.test"));
    }

    #[test]
    fn encodes_what_a_component_does_not_allow() {
        let components = UrlComponents::parse("https://e.test/a b|ü").unwrap();
        assert_eq!(components.percent_encoded_path, "/a%20b%7C%C3%BC");
        assert_eq!(components.path(), "/a b|ü");
        assert_eq!(UrlComponents::parse("https://e.test/a%20%zz").unwrap().percent_encoded_path, "/a%2520%25zz");
        assert_eq!(UrlComponents::parse("https://e.test/%C3%28").unwrap().path(), "");
        assert_eq!(UrlComponents::parse("https://e.test/a%2Fb/c").unwrap().path(), "/a/b/c");
    }

    #[test]
    fn rejects_unreadable_authorities() {
        for text in ["https://exa mple.test/", "http://e.test:abc/", "http://e.test:80:80/", "http://[::1/"] {
            assert_eq!(UrlComponents::parse(text), None, "{text}");
        }
        assert_eq!(UrlComponents::parse("http://e.test:/x").unwrap().port, None);
        assert_eq!(UrlComponents::parse("http://e.test:99999/").unwrap().port, Some(99_999));
    }

    #[test]
    fn query_items_keep_repeats_empty_pieces_and_plus_signs() {
        let some = |text: &str| Some(text.to_owned());
        assert_eq!(items("https://example.test/items?a=1&a=2"), vec![("a".into(), some("1")), ("a".into(), some("2"))]);
        assert_eq!(
            items("https://e.test/?a&b=&=c&d=1+2"),
            vec![("a".into(), None), ("b".into(), some("")), (String::new(), some("c")), ("d".into(), some("1+2"))]
        );
        assert_eq!(items("http://e.test/?&"), vec![(String::new(), None), (String::new(), None)]);
        assert_eq!(items("https://e.test/a?x=%C3%28"), vec![("x".into(), None)]);
        assert_eq!(UrlComponents::parse("https://e.test/a").unwrap().query_items(), None);
    }

    #[test]
    fn percent_decoding_refuses_malformed_escapes() {
        assert_eq!(removing_percent_encoding("%20a").as_deref(), Some(" a"));
        assert_eq!(removing_percent_encoding("%zz"), None);
        assert_eq!(removing_percent_encoding("%E2%82"), None);
        assert_eq!(removing_percent_encoding("+").as_deref(), Some("+"));
    }
}
