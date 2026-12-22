//! The hosts that go through this Mac. An entry is a host name, or a pattern where `*` stands for
//! any run of characters (dots included). Without a `*` it is that host only: `example.com` does
//! not cover `a.example.com`.

pub struct NetworkSharingDomains;

impl NetworkSharingDomains {
    /// `  https://HML-*.Example.com/path ` becomes `hml-*.example.com`; `None` when it is not a host
    /// name or pattern with a dot. The last two labels hold no `*`, so an entry is never a bare
    /// top-level domain. An IP address is refused: the list is names, which this Mac's DNS resolves.
    pub fn normalized(text: &str) -> Option<String> {
        let lowered = text.trim().to_lowercase();
        let mut host = lowered.as_str();
        if let Some((_, rest)) = host.split_once("://") {
            host = rest;
        }
        let host = host.split(['/', ':', '?', '#']).next().unwrap_or_default().trim_end_matches('.');
        let labels: Vec<&str> = host.split('.').collect();
        let valid = host.len() <= 253
            && labels.len() >= 2
            && labels.iter().all(|label| is_label(label, true))
            && !labels.iter().rev().take(2).any(|label| label.contains('*'))
            && !labels.last().is_none_or(|last| last.chars().all(char::is_numeric));
        valid.then(|| host.to_owned())
    }

    /// Whether `host` is a name the entries in `domains` list. Only a plain host name is ever
    /// covered, so what the system would cut at some other byte never matches.
    pub fn cover(host: &str, domains: &[String]) -> bool {
        let host = host.to_lowercase();
        let host = host.strip_suffix('.').unwrap_or(&host);
        Self::is_host_name(host) && domains.iter().any(|pattern| Self::matches(host, pattern))
    }

    /// Glob with `*` only, anchored at both ends: what `shExpMatch` does in the proxy file for these
    /// entries, so the device and this Mac agree on which hosts go through.
    pub fn matches(host: &str, pattern: &str) -> bool {
        let parts: Vec<&str> = pattern.split('*').collect();
        let [first, middle @ .., last] = parts.as_slice() else { return host == pattern };
        if host.len() < first.len() + last.len() {
            return false;
        }
        let Some(mut rest) = host.strip_prefix(first).and_then(|rest| rest.strip_suffix(last)) else { return false };
        for part in middle.iter().filter(|part| !part.is_empty()) {
            let Some(at) = rest.find(part) else { return false };
            rest = &rest[at + part.len()..];
        }
        true
    }

    /// Only what a host name can hold, in lowercase. The system cuts a name at some other bytes, so
    /// one that ends in a domain of the list could lead to another server.
    pub fn is_host_name(host: &str) -> bool {
        let name = host.strip_suffix('.').unwrap_or(host);
        name.len() <= 253 && name.split('.').all(|label| is_label(label, false))
    }
}

fn is_label(label: &str, pattern: bool) -> bool {
    (1..=63).contains(&label.len())
        && !label.starts_with('-')
        && !label.ends_with('-')
        && label.bytes().all(|byte| {
            (pattern && byte == b'*')
                || byte.is_ascii_lowercase()
                || byte.is_ascii_digit()
                || byte == b'-'
                || byte == b'_'
        })
}
