import Foundation

/// What the listener says itself. Every answer closes its connection.
enum NetworkSharingResponse {
    static let established = Array("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
    static let refused = response("403 Forbidden")
    static let notFound = response("404 Not Found")
    static let badRequest = response("400 Bad Request")
    static let unavailable = response("502 Bad Gateway")

    /// `connects`: the origins the page asks besides this one.
    static func page(_ html: String, connects: [String] = []) -> [UInt8] {
        // The page talks to this Mac only: nothing in it may load from, or send to, anywhere else.
        response("200 OK", headers: [
            "Content-Type: text/html; charset=utf-8",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
                + "connect-src \((["'self'"] + connects).joined(separator: " ")); frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
            "Referrer-Policy: no-referrer",
        ], body: html)
    }

    static func json(_ text: String) -> [UInt8] {
        response("200 OK", headers: ["Content-Type: application/json"], body: text)
    }

    /// The device's Wi-Fi settings have its address. Only this answer lets the page read it.
    static let checked = response("200 OK", headers: ["Access-Control-Allow-Origin: *"])

    static func redirect(to path: String) -> [UInt8] {
        response("303 See Other", headers: ["Location: \(path)"])
    }

    /// To the steps of the device an invitation is for. The browser keeps which one it is, and says so only
    /// when it opens another invitation.
    static func added(code: String) -> [UInt8] {
        response("303 See Other", headers: [
            "Location: /setup/\(code)",
            "Set-Cookie: \(NetworkSharingRequest.deviceCookie)=\(code); Path=/add; Max-Age=31536000; HttpOnly; SameSite=Lax",
        ])
    }

    /// The automatic proxy file: the hosts listed go through this Mac, everything else straight out. A listed
    /// host never goes straight out: it is one only the Mac's network reaches, and a device that falls back to
    /// a direct connection when this Mac does not answer keeps using it for minutes, reaching the wrong server.
    static func proxyFile(domains: [String], macHost: String, port: Int) -> [UInt8] {
        // Normalized entries hold only letters, digits, hyphens, underscores, dots and `*`: `shExpMatch` reads them
        // as the glob they are. This Mac checks every host again before it relays.
        let list = domains.map { "\"\($0)\"" }.joined(separator: ", ")
        return response("200 OK", headers: ["Content-Type: application/x-ns-proxy-autoconfig"], body: """
        function FindProxyForURL(url, host) {
          var domains = [\(list)];
          host = host.toLowerCase();
          if (host.charAt(host.length - 1) === ".") host = host.slice(0, -1);
          if (host === "\(NetworkSharingRequest.checkHost)") return "PROXY \(macHost):\(port)";
          for (var i = 0; i < domains.length; i++) {
            if (shExpMatch(host, domains[i])) return "PROXY \(macHost):\(port)";
          }
          return "DIRECT";
        }

        """)
    }

    static func headOnly(_ response: [UInt8]) -> [UInt8] {
        guard let end = Data(response).range(of: Data("\r\n\r\n".utf8)) else { return response }
        return Array(response[..<end.upperBound])
    }

    private static func response(_ status: String, headers: [String] = [], body: String = "") -> [UInt8] {
        let lines = ["HTTP/1.1 \(status)"] + headers + [
            "Content-Length: \(body.utf8.count)", "Cache-Control: no-store", "Connection: close", "", "",
        ]
        return Array((lines.joined(separator: "\r\n") + body).utf8)
    }
}
