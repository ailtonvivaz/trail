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

    /// The automatic proxy file: the domains through this Mac, everything else straight out. A domain also
    /// goes straight out while this Mac does not answer, so a public site keeps opening with Trail closed.
    static func proxyFile(domains: [String], macHost: String, port: Int) -> [UInt8] {
        // Normalized domains hold only letters, digits, hyphens, underscores and dots.
        let list = domains.map { "\"\($0)\"" }.joined(separator: ", ")
        return response("200 OK", headers: ["Content-Type: application/x-ns-proxy-autoconfig"], body: """
        function FindProxyForURL(url, host) {
          var domains = [\(list)];
          host = host.toLowerCase();
          if (host === "\(NetworkSharingRequest.checkHost)") return "PROXY \(macHost):\(port)";
          for (var i = 0; i < domains.length; i++) {
            if (host === domains[i] || dnsDomainIs(host, "." + domains[i])) return "PROXY \(macHost):\(port); DIRECT";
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
