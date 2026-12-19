import Crypto
import Foundation

public protocol DeviceReferenceDigesting: Sendable {
    func digest(_ canonicalDeviceID: String) -> String
}

public struct SHA256DeviceReferenceDigest: DeviceReferenceDigesting {
    public init() {}

    public func digest(_ canonicalDeviceID: String) -> String {
        SHA256.hash(data: Data(canonicalDeviceID.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

/// Which devices a selector may name.
public enum DeviceSelectionScope: Sendable {
    /// Session-scoped operations need a ready device.
    case started
    /// Lifecycle operations (start, stop) name a device in any state.
    case discovered
}

/// Deterministic, inventory-scoped human references for canonical device IDs.
///
/// References are presentation values, never identities. They are recomputed from the canonical
/// ID and extended only when the visible inventory contains a collision.
public struct DeviceReferenceCatalog: Sendable {
    public static let defaultDisplayLength = 8
    public static let minimumAcceptedLength = 4

    private let defaultDisplayLength: Int
    private let minimumAcceptedLength: Int
    private let digester: any DeviceReferenceDigesting

    public init(
        defaultDisplayLength: Int = Self.defaultDisplayLength,
        minimumAcceptedLength: Int = Self.minimumAcceptedLength,
        digester: any DeviceReferenceDigesting = SHA256DeviceReferenceDigest()
    ) {
        precondition(defaultDisplayLength >= minimumAcceptedLength)
        precondition(minimumAcceptedLength > 0)
        self.defaultDisplayLength = defaultDisplayLength
        self.minimumAcceptedLength = minimumAcceptedLength
        self.digester = digester
    }

    public func references(
        for devices: [DeviceDescriptor]
    ) throws -> [DeviceID: String] {
        let orderedIDs = Array(Set(devices.map(\.deviceID))).sorted()
        let digests = Dictionary(uniqueKeysWithValues: orderedIDs.map {
            ($0, digester.digest($0.rawValue).lowercased())
        })
        for (deviceID, digest) in digests {
            guard digest.count >= defaultDisplayLength,
                  digest.utf8.allSatisfy(Self.isLowercaseHexadecimal)
            else {
                throw TrailError(
                    code: .internal,
                    message: "The device reference digest is invalid.",
                    details: [.init(key: "deviceId", value: deviceID.rawValue)]
                )
            }
        }

        var references: [DeviceID: String] = [:]
        for deviceID in orderedIDs {
            guard let digest = digests[deviceID] else { continue }
            var length = defaultDisplayLength
            while digests.contains(where: { otherID, otherDigest in
                otherID != deviceID && otherDigest.prefix(length) == digest.prefix(length)
            }) {
                length += 1
                guard length <= digest.count else {
                    throw TrailError(
                        code: .deviceIdentityConflict,
                        message: "Two canonical device IDs produced the same reference digest.",
                        details: [.init(key: "deviceId", value: deviceID.rawValue)]
                    )
                }
            }
            references[deviceID] = String(digest.prefix(length))
        }
        return references
    }

    public func resolve(
        _ selector: String,
        from devices: [DeviceDescriptor],
        scope: DeviceSelectionScope = .started
    ) throws -> DeviceDescriptor {
        do {
            return try match(selector, from: devices, scope: scope)
        } catch let missing as TrailError where scope == .started && missing.code == .deviceNotFound {
            // A selector that names a known device that is not started (an unplugged phone, a
            // stopped simulator) says so, whatever form it takes, as a canonical ID already does.
            let known: DeviceDescriptor
            do {
                known = try match(selector, from: devices, scope: .discovered)
            } catch let other as TrailError where other.code == .deviceNotFound || other.code == .deviceAmbiguous {
                throw missing
            }
            return try requireStarted(known, selector: selector)
        }
    }

    private func match(
        _ selector: String,
        from devices: [DeviceDescriptor],
        scope: DeviceSelectionScope
    ) throws -> DeviceDescriptor {
        guard !selector.isEmpty else {
            throw invalidSelector(selector, reason: "empty")
        }

        // A resolved ID can outlive the device's presence, including while awaiting confirmation.
        // Never reinterpret that identity as another device's display name.
        if let id = DeviceID(rawValue: selector) {
            let canonical = try requireUnique(
                devices.filter { $0.deviceID == id }, selector: selector, kind: "canonical"
            )
            return switch scope {
            case .started: try requireStarted(canonical, selector: selector)
            case .discovered: canonical
            }
        }

        let eligible = devices
            .filter { scope == .discovered || $0.observedState == .started }
            .sorted(by: DeviceDescriptor.deterministicLessThan)
        let references = try references(for: eligible)
        if selector.count >= minimumAcceptedLength,
           selector.utf8.allSatisfy(Self.isLowercaseHexadecimal)
        {
            let matches = eligible.filter { descriptor in
                guard let reference = references[descriptor.deviceID] else { return false }
                let completeDigest = digester.digest(descriptor.deviceID.rawValue).lowercased()
                return reference.hasPrefix(selector) || completeDigest.hasPrefix(selector)
            }
            if !matches.isEmpty {
                return try requireUnique(matches, selector: selector, kind: "reference")
            }
        }

        let nameMatches = eligible.filter { $0.name == selector }
        if !nameMatches.isEmpty {
            return try requireUnique(nameMatches, selector: selector, kind: "name")
        }

        if let platform = DevicePlatform(rawValue: selector) {
            let platformMatches = eligible.filter { $0.platform == platform }
            return try requireUnique(platformMatches, selector: selector, kind: "platform")
        }

        throw TrailError(
            code: .deviceNotFound,
            message: "The device selector did not match a started device.",
            details: [
                .init(key: "selector", value: selector),
                .init(key: "candidateCount", value: "0"),
            ]
        )
    }

    private func requireUnique(
        _ matches: [DeviceDescriptor],
        selector: String,
        kind: String
    ) throws -> DeviceDescriptor {
        guard let first = matches.first else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device selector did not match a started device.",
                details: [
                    .init(key: "selector", value: selector),
                    .init(key: "selectorKind", value: kind),
                    .init(key: "candidateCount", value: "0"),
                ]
            )
        }
        guard matches.count == 1 else {
            throw TrailError(
                code: .deviceAmbiguous,
                message: "The device selector matched more than one started device.",
                details: [
                    .init(key: "selector", value: selector),
                    .init(key: "selectorKind", value: kind),
                    .init(key: "candidateCount", value: String(matches.count)),
                ] + matches.map {
                    .init(key: "candidate", value: $0.deviceID.rawValue)
                }
            )
        }
        return first
    }

    private func requireStarted(
        _ device: DeviceDescriptor,
        selector: String
    ) throws -> DeviceDescriptor {
        guard device.observedState == .started else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The selected device is not started.",
                details: [
                    .init(key: "selector", value: selector),
                    .init(key: "deviceId", value: device.deviceID.rawValue),
                    .init(key: "observedState", value: device.observedState.rawValue),
                ] + (device.presence == .disconnected ? [.init(key: "reason", value: "disconnected")] : [])
            )
        }
        return device
    }

    private func invalidSelector(_ selector: String, reason: String) -> TrailError {
        TrailError(
            code: .invalidArgument,
            message: "The device selector is invalid.",
            details: [
                .init(key: "selector", value: selector),
                .init(key: "reason", value: reason),
            ]
        )
    }

    private static func isLowercaseHexadecimal(_ byte: UInt8) -> Bool {
        (48 ... 57).contains(byte) || (97 ... 102).contains(byte)
    }
}
