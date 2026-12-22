//! The parts of a URL that dev server settings and bundle frames are read by.

pub(crate) struct UrlParts<'a> {
    pub scheme: &'a str,
    /// Only a port the URL spells out.
    pub port: Option<u16>,
    pub path: &'a str,
}

/// `scheme://authority/path`, or `None` when there is no host or the port is not a number.
pub(crate) fn parse(url: &str) -> Option<UrlParts<'_>> {
    let (scheme, rest) = url.split_once("://")?;
    if scheme.is_empty() || !scheme.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.')) {
        return None;
    }
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let (authority, tail) = rest.split_at(end);
    let authority = authority.rsplit_once('@').map_or(authority, |(_, host)| host);
    let (host, port) = match authority.strip_prefix('[') {
        Some(bracketed) => {
            let (host, after) = bracketed.split_once(']')?;
            (host, after.strip_prefix(':'))
        }
        None => match authority.split_once(':') {
            Some((host, port)) => (host, Some(port)),
            None => (authority, None),
        },
    };
    if host.is_empty() || authority.contains(char::is_whitespace) {
        return None;
    }
    let port = match port {
        None | Some("") => None,
        Some(port) => Some(port.parse().ok()?),
    };
    let path = &tail[..tail.find(['?', '#']).unwrap_or(tail.len())];
    Some(UrlParts { scheme, port, path })
}
