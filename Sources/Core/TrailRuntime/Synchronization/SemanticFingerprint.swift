import Crypto
import Foundation

enum SemanticFingerprint {
    static func stableID(fields: [String?]) -> String {
        "stable-\(digest(fields))"
    }

    static func snapshot(
        applicationID: String,
        geometry: ScreenGeometry,
        elements: [PerceptionElement]
    ) -> String {
        var fields: [String?] = [
            applicationID,
            quantized(geometry.viewportInScreenPoints.x),
            quantized(geometry.viewportInScreenPoints.y),
            quantized(geometry.viewportInScreenPoints.width),
            quantized(geometry.viewportInScreenPoints.height),
            String(geometry.scale),
            geometry.orientation.rawValue,
            geometry.devicePhysicalOrientation?.rawValue,
            geometry.pixelSize.map { String($0.width) },
            geometry.pixelSize.map { String($0.height) },
        ]
        if let display = geometry.display {
            // A posture change lights another panel: the same tree there is a different screen.
            fields.append(contentsOf: [
                String(display.identifier),
                display.posture?.rawValue,
                String(display.contentRotation),
            ])
        }
        fields.reserveCapacity(fields.count + elements.count * 17)
        for element in elements {
            // `checked` is state, like `selected`: a tap on a switch whose platform reports only
            // the check state (Android) changes nothing else, and a completion that cannot see it
            // times out on an action that worked. `heading`/`checkable` describe what the element
            // is, never what it is doing, so they stay out.
            fields.append(contentsOf: [
                element.stableID,
                String(element.depth),
                element.role.rawValue,
                element.platformRole,
                element.accessibilityIdentifier,
                element.label,
                element.title,
                element.value,
                element.placeholder,
                quantized(element.frameInScreenPoints.x),
                quantized(element.frameInScreenPoints.y),
                quantized(element.frameInScreenPoints.width),
                quantized(element.frameInScreenPoints.height),
                element.enabled ? "1" : "0",
                element.focused.map { $0 ? "1" : "0" },
                element.selected.map { $0 ? "1" : "0" },
                element.checked.map { $0 ? "1" : "0" },
            ])
        }
        return digest(fields)
    }

    private static func quantized(_ value: Double) -> String {
        String(Int64((value * 2).rounded()))
    }

    private static func digest(_ fields: [String?]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(fields.reduce(0) { $0 + ($1?.utf8.count ?? 0) + 8 })
        for field in fields {
            guard let field else {
                append(UInt64.max, to: &bytes)
                continue
            }
            let value = Array(field.utf8)
            append(UInt64(value.count), to: &bytes)
            bytes.append(contentsOf: value)
        }
        return SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
    }

    private static func append(_ value: UInt64, to bytes: inout [UInt8]) {
        bytes.append(UInt8(truncatingIfNeeded: value >> 56))
        bytes.append(UInt8(truncatingIfNeeded: value >> 48))
        bytes.append(UInt8(truncatingIfNeeded: value >> 40))
        bytes.append(UInt8(truncatingIfNeeded: value >> 32))
        bytes.append(UInt8(truncatingIfNeeded: value >> 24))
        bytes.append(UInt8(truncatingIfNeeded: value >> 16))
        bytes.append(UInt8(truncatingIfNeeded: value >> 8))
        bytes.append(UInt8(truncatingIfNeeded: value))
    }
}

struct StableIdentityContext {
    private struct SiblingKey: Hashable {
        let parentIndex: Int?
        let role: PerceptionRole
        let identifier: String?
    }

    private let duplicateCounts: [SiblingKey: Int]
    private var ordinals: [SiblingKey: Int] = [:]

    init(observation: PlatformPerceptionObservation) {
        var counts: [SiblingKey: Int] = [:]
        for node in observation.nodes {
            let key = SiblingKey(
                parentIndex: node.parentIndex,
                role: node.role,
                identifier: Self.normalized(node.accessibilityIdentifier)
            )
            counts[key, default: 0] += 1
        }
        duplicateCounts = counts
    }

    mutating func stableID(
        for node: PlatformPerceptionNode,
        parentStableID: String?
    ) -> String {
        let identifier = Self.normalized(node.accessibilityIdentifier)
        let key = SiblingKey(
            parentIndex: node.parentIndex,
            role: node.role,
            identifier: identifier
        )
        let ordinal = ordinals[key, default: 0]
        ordinals[key] = ordinal + 1
        let needsOrdinal = identifier == nil || duplicateCounts[key, default: 0] > 1
        return SemanticFingerprint.stableID(fields: [
            parentStableID,
            node.role.rawValue,
            identifier,
            needsOrdinal ? String(ordinal) : nil,
        ])
    }

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
