import Foundation
import TrailRuntime

/// The `openURL` wire of a physical iPhone: the CoreDevice app service's
/// `launchapplication` feature with `options.payloadURL = {relative: <url>}`. The device opens the URL in the
/// named app (a custom scheme reaches an already running app in the same process); a plain string for
/// `payloadURL` is refused ("dictionary required here"). Encoder only: the call goes through
/// `IOSCoreDeviceInvoking`.
enum IOSDeviceOpenURL {
    static let service = "com.apple.coredevice.appservice"
    static let feature = "com.apple.coredevice.feature.launchapplication"
    static let safariBundleIdentifier = "com.apple.mobilesafari"

    /// The app that receives the URL: the named one; Safari for http and https; otherwise the installed app that
    /// declares the scheme (`CFBundleURLSchemes`, read from the app list), the user's app over Apple's. A scheme
    /// several user apps declare goes through Safari, so iOS picks the app as it does for a tap on a link (the
    /// user confirms "Open in …?"). No app declaring it is `url_scheme_unhandled`.
    static func bundleIdentifier(
        for url: URL,
        application: String?,
        installed: () async throws -> [IOSDeviceInstalledApp]
    ) async throws -> String {
        if let application, !application.isEmpty { return application }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" { return safariBundleIdentifier }
        let declaring = try await installed().filter { app in
            app.urlSchemes?.contains { $0.lowercased() == scheme } == true
        }
        let userApps = declaring.filter { !$0.isFirstParty }
        let candidates = userApps.isEmpty ? declaring : userApps
        switch candidates.count {
        case 1: return candidates[0].bundleIdentifier
        case 0:
            throw TrailError(
                code: .invalidArgument,
                message: "No installed app opens \(scheme): links. Install the app that handles them.",
                details: [
                    .init(key: "reason", value: "url_scheme_unhandled"),
                    .init(key: "field", value: "url"),
                ]
            )
        default: return safariBundleIdentifier
        }
    }

    /// The input plist (XML) of the invocation. The launch options are the usual ones, plus `payloadURL`.
    static func input(bundleIdentifier: String, url: URL) throws -> Data {
        // Required by iOS 27 ("Expected to find key platformSpecificOptions"): an XML plist of an
        // empty dictionary, as the library's own launch send it.
        let platformOptions = try PropertyListSerialization.data(
            fromPropertyList: [String: Any](), format: .xml, options: 0
        )
        let input: [String: Any] = [
            "applicationSpecifier": ["bundleIdentifier": ["_0": bundleIdentifier]],
            "options": [
                "arguments": [String](),
                "environmentVariables": [String: String](),
                "standardIOUsesPseudoterminals": true,
                "startStopped": false,
                "terminateExisting": false,
                "user": ["active": true],
                "payloadURL": ["relative": url.absoluteString],
                "platformSpecificOptions": platformOptions,
            ] as [String: Any],
            "standardIOIdentifiers": [String: Any](),
        ]
        return try PropertyListSerialization.data(fromPropertyList: input, format: .xml, options: 0)
    }
}
