import Foundation

/// The two spellings of the Mac's pairing link, and the one rule that matters for both: the
/// one-time secret never travels in a place a server can see.
///
/// - Universal link `https://gettrail.dev/pair#v=1&id=…&k=…`: every field sits in the URL
///   **fragment**. A browser never sends the fragment to the server, so the secret stays out of
///   the site's requests, Cloudflare's logs and the `Referer` of any link on the page.
/// - Own scheme `trail://pair?v=1&id=…&k=…` (older QR codes and links; still accepted).
///
/// A universal link that carries a field in the path or in the query is refused, not read: the
/// person's browser already sent it to the server.
public enum TrailPairingLinkFormat {
    public static let universalHost = "gettrail.dev"
    public static let universalPath = "/pair"
    public static let ownScheme = "trail"
    public static let ownHost = "pair"

    /// The link the daemon puts in the QR and behind "Copy Link".
    public static func universalURL(items: [URLQueryItem]) -> String {
        var query = URLComponents()
        query.queryItems = items
        var components = URLComponents()
        components.scheme = "https"
        components.host = universalHost
        components.path = universalPath
        components.percentEncodedFragment = query.percentEncodedQuery
        return components.string ?? ""
    }

    /// True when `text` is a link this format reads: the QR scanners use it to skip other codes.
    public static func isPairingLink(_ url: URL) -> Bool {
        items(from: url) != nil
    }

    /// The fields of a pairing link in either spelling, or nil for anything else, including a
    /// universal link that does not keep every field in its fragment.
    public static func items(from url: URL) -> [URLQueryItem]? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        switch components.scheme?.lowercased() {
        case ownScheme:
            guard components.host == ownHost else { return nil }
            return components.queryItems
        case "https":
            guard components.host?.lowercased() == universalHost,
                  components.port == nil, components.user == nil, components.password == nil,
                  components.path == universalPath,
                  components.percentEncodedQuery == nil,
                  let fragment = components.percentEncodedFragment, !fragment.isEmpty
            else { return nil }
            var reader = URLComponents()
            reader.percentEncodedQuery = fragment
            return reader.queryItems
        default:
            return nil
        }
    }
}
