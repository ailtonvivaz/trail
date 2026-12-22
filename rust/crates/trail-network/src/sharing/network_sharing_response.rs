//! What the listener says itself. Every answer closes its connection.

use crate::sharing::network_sharing_request::NetworkSharingRequest;

pub struct NetworkSharingResponse;

impl NetworkSharingResponse {
    pub const ESTABLISHED: &'static [u8] = b"HTTP/1.1 200 Connection Established\r\n\r\n";

    pub fn refused() -> Vec<u8> {
        response("403 Forbidden", &[], "")
    }

    pub fn not_found() -> Vec<u8> {
        response("404 Not Found", &[], "")
    }

    pub fn bad_request() -> Vec<u8> {
        response("400 Bad Request", &[], "")
    }

    pub fn unavailable() -> Vec<u8> {
        response("502 Bad Gateway", &[], "")
    }

    /// `connects`: the origins the page asks besides this one.
    pub fn page(html: &str, connects: &[String]) -> Vec<u8> {
        let mut sources = vec!["'self'"];
        sources.extend(connects.iter().map(String::as_str));
        // The page talks to this Mac only: nothing in it may load from, or send to, anywhere else.
        let policy = format!(
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; \
             connect-src {}; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
            sources.join(" ")
        );
        response("200 OK", &["Content-Type: text/html; charset=utf-8", &policy, "Referrer-Policy: no-referrer"], html)
    }

    pub fn json(text: &str) -> Vec<u8> {
        response("200 OK", &["Content-Type: application/json"], text)
    }

    /// The device's Wi-Fi settings have its address. Only this answer lets the page read it.
    pub fn checked() -> Vec<u8> {
        response("200 OK", &["Access-Control-Allow-Origin: *"], "")
    }

    pub fn redirect(path: &str) -> Vec<u8> {
        response("303 See Other", &[&format!("Location: {path}")], "")
    }

    /// To the steps of the device an invitation is for. The browser keeps which one it is, and says
    /// so only when it opens another invitation.
    pub fn added(code: &str) -> Vec<u8> {
        let location = format!("Location: /setup/{code}");
        let cookie = format!(
            "Set-Cookie: {}={code}; Path=/add; Max-Age=31536000; HttpOnly; SameSite=Lax",
            NetworkSharingRequest::DEVICE_COOKIE
        );
        response("303 See Other", &[&location, &cookie], "")
    }

    /// The automatic proxy file: the hosts listed go through this Mac, everything else straight out.
    /// A listed host never goes straight out: it is one only the Mac's network reaches, and a device
    /// that falls back to a direct connection when this Mac does not answer keeps using it for
    /// minutes, reaching the wrong server.
    pub fn proxy_file(domains: &[String], mac_host: &str, port: u16) -> Vec<u8> {
        // Normalized entries hold only letters, digits, hyphens, underscores, dots and `*`:
        // `shExpMatch` reads them as the glob they are. This Mac checks every host again before it
        // relays.
        let list = domains.iter().map(|domain| format!("\"{domain}\"")).collect::<Vec<_>>().join(", ");
        let check_host = NetworkSharingRequest::CHECK_HOST;
        let body = format!(
            r#"function FindProxyForURL(url, host) {{
  var domains = [{list}];
  host = host.toLowerCase();
  if (host.charAt(host.length - 1) === ".") host = host.slice(0, -1);
  if (host === "{check_host}") return "PROXY {mac_host}:{port}";
  for (var i = 0; i < domains.length; i++) {{
    if (shExpMatch(host, domains[i])) return "PROXY {mac_host}:{port}";
  }}
  return "DIRECT";
}}
"#
        );
        response("200 OK", &["Content-Type: application/x-ns-proxy-autoconfig"], &body)
    }

    pub fn head_only(response: &[u8]) -> Vec<u8> {
        match response.windows(4).position(|window| window == b"\r\n\r\n") {
            Some(end) => response[..end + 4].to_vec(),
            None => response.to_vec(),
        }
    }
}

fn response(status: &str, headers: &[&str], body: &str) -> Vec<u8> {
    let status_line = format!("HTTP/1.1 {status}");
    let length = format!("Content-Length: {}", body.len());
    let mut lines = vec![status_line.as_str()];
    lines.extend_from_slice(headers);
    lines.extend([length.as_str(), "Cache-Control: no-store", "Connection: close", "", ""]);
    let mut bytes = lines.join("\r\n").into_bytes();
    bytes.extend_from_slice(body.as_bytes());
    bytes
}
