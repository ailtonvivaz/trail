import Foundation

/// How a device's runtime reads in a list, the same on Trail Desktop and Trail Remote.
public enum DeviceRuntimeName {
    /// "iOS 27.2" from `com.apple.CoreSimulator.SimRuntime.iOS-27-2`; a runtime built for one
    /// device type ("iOS-27-2-iPhone19-4") keeps the OS and its version only. Other runtimes
    /// (Android) read as they are.
    public static func display(_ runtime: String?) -> String? {
        guard let runtime, !runtime.isEmpty else { return nil }
        let simulatorPrefix = "com.apple.CoreSimulator.SimRuntime."
        guard runtime.hasPrefix(simulatorPrefix) else { return runtime }
        let components = runtime.dropFirst(simulatorPrefix.count).split(separator: "-")
        let version = components.dropFirst().prefix { $0.allSatisfy(\.isNumber) }
        guard !version.isEmpty else { return String(runtime.dropFirst(simulatorPrefix.count)) }
        return "\(components[0]) \(version.joined(separator: "."))"
    }

    /// The OS version alone ("27.2"), as the lists show it at the row's trailing edge; the full
    /// name when it has no version.
    public static func version(_ runtime: String?) -> String? {
        guard let display = display(runtime) else { return nil }
        guard let match = display.firstMatch(of: #/\d+(?:\.\d+)*/#) else { return display }
        return String(match.output)
    }
}

/// The order device lists use: iOS before Android, then by name, runtime and ID.
public enum DeviceListOrder {
    public struct Key: Sendable {
        let isAndroid: Bool
        let name: String
        let runtime: String
        let id: String

        public init(isAndroid: Bool, name: String, runtime: String?, id: String) {
            self.isAndroid = isAndroid
            self.name = DeviceListOrder.normalized(name)
            self.runtime = DeviceListOrder.normalized(runtime ?? "")
            self.id = id
        }
    }

    public static func areInOrder(_ lhs: Key, _ rhs: Key) -> Bool {
        if lhs.isAndroid != rhs.isAndroid { return !lhs.isAndroid }
        if lhs.name != rhs.name { return lhs.name < rhs.name }
        if lhs.runtime != rhs.runtime { return lhs.runtime < rhs.runtime }
        return lhs.id < rhs.id
    }

    /// Case, diacritics and punctuation folded away, so "iPhone 17 Pro" and "iphone-17-pro"
    /// sort and match alike.
    public static func normalized(_ value: String) -> String {
        let folded = value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
        let scalars = folded.unicodeScalars.map { scalar -> UnicodeScalar in
            CharacterSet.alphanumerics.contains(scalar) ? scalar : " "
        }
        return String(String.UnicodeScalarView(scalars))
    }
}
