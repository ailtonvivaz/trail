import Foundation

/// Decoders for the JSON `simctl` prints, reduced to the fields setup reads. Every field is
/// optional: a missing key must not cost the whole detection.
enum IOSSetupProbe {
    /// `xcrun simctl runtime match list -j`: `{ "iphoneos27.2": { chosenRuntimeBuild, … } }`.
    struct MatchEntry: Decodable, Sendable {
        var chosenRuntimeBuild: String?
        var defaultBuild: String?
        var platform: String?
        var sdkVersion: String?
    }

    /// `xcrun simctl runtime list -j`: `{ "<uuid>": { build, state, … } }`.
    struct RuntimeImage: Decodable, Sendable {
        var build: String?
        var state: String?
        var version: String?
        var runtimeIdentifier: String?
        var platformIdentifier: String?
    }

    struct DeviceTypeRef: Decodable, Sendable {
        var name: String?
        var identifier: String?
        var productFamily: String?
    }

    /// `xcrun simctl list -j runtimes`.
    struct RuntimeList: Decodable, Sendable {
        struct Runtime: Decodable, Sendable {
            var identifier: String?
            var version: String?
            var buildversion: String?
            var isAvailable: Bool?
            var supportedDeviceTypes: [DeviceTypeRef]?
        }

        var runtimes: [Runtime]
    }

    /// `xcrun simctl list -j devices`: `{ "devices": { "<runtime id>": [ … ] } }`.
    struct DeviceList: Decodable, Sendable {
        struct Device: Decodable, Sendable {
            var udid: String?
            var name: String?
            var state: String?
            var isAvailable: Bool?
            var deviceTypeIdentifier: String?
        }

        var devices: [String: [Device]]
    }

    /// `xcrun simctl list -j devicetypes`.
    struct DeviceTypeList: Decodable, Sendable {
        struct DeviceType: Decodable, Sendable {
            var name: String?
            var identifier: String?
            var productFamily: String?
            var minRuntimeVersion: Int?
            var maxRuntimeVersion: Int?
        }

        var devicetypes: [DeviceType]
    }

    struct Match: Sendable, Hashable {
        var build: String
        var sdkVersion: String?
    }

    /// The runtime build matched to the newest iphoneos SDK: `chosenRuntimeBuild`, else
    /// `defaultBuild`.
    static func match(_ entries: [String: MatchEntry]) -> Match? {
        let iPhoneOS = entries.values.filter { $0.platform == "com.apple.platform.iphoneos" }
        let newest = iPhoneOS.max { lhs, rhs in
            (lhs.sdkVersion ?? "").compare(rhs.sdkVersion ?? "", options: .numeric) == .orderedAscending
        }
        guard let entry = newest,
              let build = entry.chosenRuntimeBuild ?? entry.defaultBuild
        else { return nil }
        return Match(build: build, sdkVersion: entry.sdkVersion)
    }

    /// The Ready image of `build`, if installed.
    static func readyImage(_ images: [String: RuntimeImage], build: String) -> RuntimeImage? {
        images.values.first {
            $0.build == build && $0.state == "Ready"
                && ($0.platformIdentifier ?? "com.apple.platform.iphonesimulator")
                    == "com.apple.platform.iphonesimulator"
        }
    }

    /// `18` for `iPhone 18 Pro`; `nil` for anything else (Max, Plus, e, Air, Duo).
    static func proGeneration(_ name: String) -> Int? {
        guard name.hasPrefix("iPhone "), name.hasSuffix(" Pro") else { return nil }
        let middle = name.dropFirst("iPhone ".count).dropLast(" Pro".count)
        return Int(middle)
    }

    /// The default simulator model: the newest iPhone "Pro" (not Max) among `candidates`.
    ///
    /// Rule: of the iPhone-family types, the ones named exactly `iPhone <N> Pro` compete, highest
    /// `N` wins (the name is the stable signal; list order is not documented, though CoreSimulator
    /// happens to print newest first). With no such type, the first iPhone-family type in list
    /// order is the fallback, so a runtime with an unusual device lineup still gets a model.
    static func defaultDeviceType(_ candidates: [DeviceTypeRef]) -> (name: String, identifier: String)? {
        let phones = candidates.compactMap { candidate -> (name: String, identifier: String)? in
            guard candidate.productFamily == "iPhone",
                  let name = candidate.name, let identifier = candidate.identifier
            else { return nil }
            return (name, identifier)
        }
        let pros = phones.compactMap { phone -> (generation: Int, name: String, identifier: String)? in
            guard let generation = proGeneration(phone.name) else { return nil }
            return (generation, phone.name, phone.identifier)
        }
        if let best = pros.max(by: { $0.generation < $1.generation }) {
            return (best.name, best.identifier)
        }
        return phones.first
    }

    /// CoreSimulator encodes a runtime version as `major << 16 | minor << 8 | patch`.
    static func encodedVersion(_ text: String) -> Int? {
        let parts = text.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(where: { $0 == nil }) else { return nil }
        let numbers = parts.compactMap { $0 }
        let major = numbers[0]
        let minor = numbers.count > 1 ? numbers[1] : 0
        let patch = numbers.count > 2 ? numbers[2] : 0
        return major << 16 | minor << 8 | patch
    }

    /// Device types a runtime of `version` accepts, from `simctl list devicetypes`.
    static func deviceTypes(
        _ list: DeviceTypeList,
        supportedBy version: String
    ) -> [DeviceTypeRef] {
        guard let encoded = encodedVersion(version) else { return [] }
        return list.devicetypes.compactMap { type in
            if let minimum = type.minRuntimeVersion, encoded < minimum { return nil }
            if let maximum = type.maxRuntimeVersion, encoded > maximum { return nil }
            return DeviceTypeRef(name: type.name, identifier: type.identifier, productFamily: type.productFamily)
        }
    }
}
