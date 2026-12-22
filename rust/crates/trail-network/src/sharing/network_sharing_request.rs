//! The first request of a connection to the network sharing proxy. Only its head is read: what
//! follows is relayed without being looked at.

use crate::sharing::network_sharing_domains::NetworkSharingDomains;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkSharingTarget {
    /// `CONNECT host:port`: an encrypted tunnel between the device and the server.
    Tunnel { host: String, port: u16 },
    /// A plain HTTP request for another server; `head` is what that server receives.
    Forward { host: String, port: u16, head: Vec<u8> },
    /// A request for this listener itself: the automatic proxy file or the setup page.
    Local { path: String },
    /// The setup page asking, through the proxy, whether the device's Wi-Fi settings have its
    /// address.
    Check { code: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkSharingRequest {
    pub method: String,
    pub target: NetworkSharingTarget,
    /// The name or address the device reached this Mac by, without the port.
    pub host: String,
    pub user_agent: String,
    pub accept: String,
    pub accept_language: String,
    /// The device this browser was added as, from the cookie the page left.
    pub device_code: Option<String>,
}

struct Field<'a> {
    name: String,
    line: &'a str,
    value: &'a str,
}

impl NetworkSharingRequest {
    pub const MAXIMUM_HEAD_BYTES: usize = 64 * 1024;
    /// A name that no network has: only a device whose automatic proxy file comes from here
    /// reaches it.
    pub const CHECK_HOST: &'static str = "network-sharing.trail.invalid";
    pub const DEVICE_COOKIE: &'static str = "trail-device";

    /// The model an Android device says when its system, not a browser, fetches the automatic proxy
    /// file: `Dalvik/2.1.0 (Linux; U; Android 15; Pixel 9 Build/AP4A)`. Browsers hide it.
    pub fn android_model(&self) -> Option<String> {
        if !self.user_agent.starts_with("Dalvik/") {
            return None;
        }
        let (_, after_version) = self.user_agent.split_once("; Android ")?;
        let (_, rest) = after_version.split_once("; ")?;
        let end = rest.find(" Build/").or_else(|| rest.rfind(')')).unwrap_or(rest.len());
        let model: String = rest[..end].chars().take(64).collect();
        let model = model.trim();
        (!model.is_empty()).then(|| model.to_owned())
    }

    /// A browser showing a page, not the system fetching the automatic proxy file (the system sends
    /// no `text/html`, or no browser's user agent).
    pub fn is_browser(&self) -> bool {
        self.user_agent.starts_with("Mozilla/") && self.accept.contains("text/html")
    }

    /// `None` when the head is not HTTP/1 or names no usable target. `head` ends before the blank
    /// line.
    pub fn parse(head: &[u8]) -> Option<Self> {
        let text = std::str::from_utf8(head).ok()?;
        let lines: Vec<&str> = text.split("\r\n").collect();
        // A stray line break or NUL would read differently on the server.
        let stray = |byte: u8| (byte < 0x20 && byte != 0x09) || byte == 0x7F;
        if lines.iter().any(|line| line.bytes().any(stray)) {
            return None;
        }
        let start: Vec<&str> = lines.first()?.split(' ').collect();
        let [method, url, version] = start.as_slice() else { return None };
        if !version.starts_with("HTTP/1.") || method.is_empty() {
            return None;
        }
        let fields: Vec<Field<'_>> = lines[1..]
            .iter()
            .filter_map(|line| {
                let (name, value) = line.split_once(':')?;
                Some(Field { name: name.trim().to_lowercase(), line, value: value.trim() })
            })
            .collect();
        let first = |name: &str| fields.iter().find(|field| field.name == name).map_or("", |field| field.value);
        let cookie_prefix = format!("{}=", Self::DEVICE_COOKIE);
        let device_code = fields
            .iter()
            .filter(|field| field.name == "cookie")
            .flat_map(|field| field.value.split(';'))
            .find_map(|cookie| cookie.trim().strip_prefix(&cookie_prefix))
            .map(str::to_owned);

        let target = if *method == "CONNECT" {
            let (host, port) = authority(url, 443)?;
            NetworkSharingTarget::Tunnel { host, port }
        } else if url.starts_with('/') {
            NetworkSharingTarget::Local { path: url.split(['?', '#']).next().unwrap_or_default().to_owned() }
        } else if url.get(..7).is_some_and(|scheme| scheme.eq_ignore_ascii_case("http://")) {
            let rest = &url[7..];
            let end = rest.find(['/', '?']).unwrap_or(rest.len());
            let (name, tail) = rest.split_at(end);
            let (host, port) = authority(name, 80)?;
            let path = if tail.starts_with('/') { tail.to_owned() } else { format!("/{tail}") };
            if host == Self::CHECK_HOST {
                NetworkSharingTarget::Check { code: path[1..].to_owned() }
            } else {
                // One request per connection: the next one may be for another server. The server is
                // the URL's, which was checked, not what the Host field says.
                let replaced = ["host", "connection", "proxy-connection", "proxy-authorization", "keep-alive"];
                let request_line = format!("{method} {path} {version}");
                let host_line = format!("Host: {name}");
                let mut forwarded = vec![request_line.as_str(), host_line.as_str()];
                forwarded.extend(
                    fields.iter().filter(|field| !replaced.contains(&field.name.as_str())).map(|field| field.line),
                );
                forwarded.extend(["Connection: close", "", ""]);
                NetworkSharingTarget::Forward { host, port, head: forwarded.join("\r\n").into_bytes() }
            }
        } else {
            return None;
        };
        Some(Self {
            method: (*method).to_owned(),
            target,
            host: first("host").to_lowercase().split(':').find(|part| !part.is_empty()).unwrap_or_default().to_owned(),
            user_agent: first("user-agent").to_owned(),
            accept: first("accept").to_owned(),
            accept_language: first("accept-language").to_owned(),
            device_code,
        })
    }
}

/// `host` or `host:port`. An IPv6 literal is not a name in anyone's domain list: `None`.
fn authority(text: &str, default_port: u16) -> Option<(String, u16)> {
    let parts: Vec<&str> = text.split(':').collect();
    let host = parts.first()?.to_lowercase();
    if parts.len() > 2 || !NetworkSharingDomains::is_host_name(&host) {
        return None;
    }
    match parts.get(1) {
        None => Some((host, default_port)),
        Some(port) => port.parse::<u16>().ok().filter(|port| *port > 0).map(|port| (host, port)),
    }
}

/// What the listener does with a connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkSharingAnswer {
    /// Write these bytes and close.
    Respond(Vec<u8>),
    /// Connect to the server and relay. `preface` goes to the server first (plain HTTP); without it
    /// the device is told the tunnel is open.
    Relay { device_id: String, host: String, port: u16, preface: Option<Vec<u8>> },
}
