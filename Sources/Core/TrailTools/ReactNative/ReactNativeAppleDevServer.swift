import Foundation

/// The Metro port a React Native app on an Apple device says it uses, read from its own
/// preferences (`Library/Preferences/<bundle id>.plist` in the app's data container).
///
/// Two writers, checked live (iPhone 15 Pro, React Native sample app (Expo, Debug)):
/// - React Native's dev menu "Configure Bundler" writes `RCT_jsLocation` (`host:port`).
/// - Expo's dev launcher keeps `expo.devlauncher.recentlyopenedapps`, one entry per dev server URL
///   with the time it was opened (`http://192.0.2.104:8081` on the iPhone).
///
/// Neither present: the app uses the address it was built with (`ip.txt`, `RCT_METRO_PORT`), which
/// the preferences do not say; the caller then looks at the Mac's live JavaScript servers.
public enum ReactNativeAppleDevServer {
    static let jsLocationKey = "RCT_jsLocation"
    static let expoRecentAppsKey = "expo.devlauncher.recentlyopenedapps"
    static let defaultPort = 8081

    /// The port, or nil when the preferences name no dev server (or are not a property list).
    public static func port(preferences data: Data) -> Int? {
        let plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            ReactNativeLog.inspector.debug(
                "React Native preferences unreadable: \(String(describing: error), privacy: .private)"
            )
            return nil
        }
        guard let defaults = plist as? [String: Any] else { return nil }
        if let location = defaults[jsLocationKey] as? String, let port = port(jsLocation: location) {
            return port
        }
        if let recent = defaults[expoRecentAppsKey] as? [String: Any] {
            return newestPort(recentlyOpened: recent)
        }
        return nil
    }

    /// `192.168.0.4:8082` → 8082; a host alone is the default port.
    static func port(jsLocation: String) -> Int? {
        let value = jsLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let url = URLComponents(string: value.contains("://") ? value : "http://" + value), url.host != nil {
            return url.port ?? defaultPort
        }
        return nil
    }

    /// The port of the dev server opened last.
    static func newestPort(recentlyOpened: [String: Any]) -> Int? {
        var newest: (timestamp: Double, port: Int)?
        // Sorted, so entries without a timestamp resolve the same way every time.
        for (key, value) in recentlyOpened.sorted(by: { $0.key < $1.key }) {
            let entry = value as? [String: Any]
            let url = (entry?["url"] as? String) ?? key
            guard let components = URLComponents(string: url), components.host != nil else { continue }
            let port = components.port ?? (components.scheme == "https" ? 443 : 80)
            let timestamp = (entry?["timestamp"] as? NSNumber)?.doubleValue ?? 0
            if newest == nil || timestamp > newest!.timestamp { newest = (timestamp, port) }
        }
        return newest?.port
    }
}
