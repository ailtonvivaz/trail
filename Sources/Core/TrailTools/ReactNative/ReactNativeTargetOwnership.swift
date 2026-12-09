import Foundation
import TrailRuntime

/// The line a log challenge writes: `trail-probe-` and 16 hex digits. It lands in the app's native
/// log, which Trail also shows (live in the Desktop's Logs on a moto g54), so every log Trail hands
/// out leaves it out; only the challenge reads it.
public enum ReactNativeOwnershipMarker {
    static let prefix = "trail-probe-"

    static func make() -> String {
        prefix + (0 ..< 8).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
    }

    public static func isMarker(_ message: String) -> Bool {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(prefix) else { return false }
        let nonce = text.dropFirst(prefix.count)
        return nonce.count == 16 && nonce.allSatisfy(\.isHexDigit)
    }
}

/// Writes a marker to a React Native app's native log through one of its Metro targets.
public protocol ReactNativeLogMarking: Sendable {
    /// True when the app ran the write; false when it could not be asked (no session, no hook).
    func writeMarker(_ marker: String, through target: MetroTarget, origin: String) async -> Bool
}

/// `Runtime.evaluate` of React Native's own `nativeLoggingHook(marker, info)`: the line goes to the
/// platform log (iOS `os_log` subsystem `com.facebook.react.log`, category `javascript`; Android
/// logcat `ReactNativeJS`) and, unlike `console.log`, never to the JavaScript console that React
/// Native DevTools and Trail's JavaScript logs read. Checked live with two iPhones on one
/// Metro: each marker reached only its own iPhone's log, in under a second.
///
/// Opened only on a target that allows several debuggers, so it never takes the app from React
/// Native DevTools.
public struct CDPReactNativeLogMarker: ReactNativeLogMarking {
    public init() {}

    static func expression(marker: String) -> String {
        // The marker is Trail's own `trail-probe-<hex>` (letters, digits, `-`): a plain literal.
        let literal = "\"" + marker.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") } + "\""
        return "(()=>{const h=globalThis.nativeLoggingHook;if(typeof h!==\"function\")return false;h(\(literal),1);return true})()"
    }

    public func writeMarker(_ marker: String, through target: MetroTarget, origin: String) async -> Bool {
        guard target.capabilities.supportsMultipleDebuggers else { return false }
        let connection: CDPConnection
        do {
            connection = try CDPConnection.open(target: target, origin: origin)
        } catch {
            ReactNativeLog.inspector.debug(
                "Ownership marker session not opened target=\(target.id, privacy: .private): \(String(describing: error), privacy: .private)"
            )
            return false
        }
        var written = false
        do {
            let result = try await connection.call(
                "Runtime.evaluate",
                params: EvaluateParams(expression: Self.expression(marker: marker), returnByValue: true)
            )
            written = try JSONDecoder().decode(EvaluateResult.self, from: result).result.value == true
            if !written {
                ReactNativeLog.inspector.debug(
                    "Ownership marker not written target=\(target.id, privacy: .private): no nativeLoggingHook"
                )
            }
        } catch {
            ReactNativeLog.inspector.debug(
                "Ownership marker not written target=\(target.id, privacy: .private): \(String(describing: error), privacy: .private)"
            )
        }
        await connection.close()
        return written
    }

    private struct EvaluateParams: Encodable, Sendable {
        let expression: String
        let returnByValue: Bool
    }

    private struct EvaluateResult: Decodable {
        struct Value: Decodable { let value: Bool? }
        let result: Value
    }
}

/// The selected app's log on the device being matched, opened for one ownership challenge.
public struct ReactNativeDeviceLog: Sendable {
    /// Each log line's message.
    public let messages: AsyncThrowingStream<String, any Error>
    public let close: @Sendable () async -> Void

    public init(messages: AsyncThrowingStream<String, any Error>, close: @escaping @Sendable () async -> Void) {
        self.messages = messages
        self.close = close
    }
}

/// What a physical device brings to prove which Metro target runs on it.
public struct ReactNativeOwnershipProof: Sendable {
    public let deviceID: DeviceID
    public let openLog: @Sendable () async throws -> ReactNativeDeviceLog

    public init(deviceID: DeviceID, openLog: @escaping @Sendable () async throws -> ReactNativeDeviceLog) {
        self.deviceID = deviceID
        self.openLog = openLog
    }
}

/// Which device each React Native app instance (`MetroTarget.instanceKey`) runs on, as proven by
/// a log challenge (not a name/screen/model fingerprint):
/// Trail writes `trail-probe-<nonce>` through each candidate target and watches this device's own
/// log; the target whose marker shows up runs here.
///
/// A proof is remembered per `logicalDeviceId` under its Metro, which outlives reloads and
/// relaunches, so each instance is challenged once; an instance proven to run on another device is never this one's. A marker
/// that never reached this device's log proves nothing: live, a daemon that had just opened an
/// iPhone's Session missed its own app's marker for 3 s. So an unanswered challenge is `unproven`
/// (Trail does not guess), and the device waits `retryAfter` before challenging those targets again,
/// so a status poll does not challenge every beat.
public actor ReactNativeTargetOwnership {
    public enum Outcome: Hashable, Sendable {
        case owned(MetroTarget)
        /// Every candidate was proven to run on another device.
        case notHere
        /// Some candidate could not be challenged, or more than one claims this device.
        case unproven
    }

    private struct Absence {
        let deviceID: DeviceID
        let until: ContinuousClock.Instant
    }

    private let marker: any ReactNativeLogMarking
    private let deadline: Duration
    private let rewrites: [Duration]
    private let retryAfter: Duration
    private let clock = ContinuousClock()
    private let capacity = 128
    private var owners: [String: DeviceID] = [:]
    private var ownerOrder: [String] = []
    private var absences: [String: [Absence]] = [:]

    public init(
        marker: any ReactNativeLogMarking = CDPReactNativeLogMarker(),
        deadline: Duration = .seconds(4),
        rewrites: [Duration] = [.seconds(1), .milliseconds(2_500)],
        retryAfter: Duration = .seconds(10)
    ) {
        self.marker = marker
        self.deadline = deadline
        self.rewrites = rewrites
        self.retryAfter = retryAfter
    }

    /// The candidate that runs on `proof.deviceID`, challenging the ones not known yet.
    public func owner(
        among candidates: [MetroTarget],
        proof: ReactNativeOwnershipProof,
        origin: String
    ) async -> Outcome {
        let device = proof.deviceID
        let now = clock.now
        let owner: (MetroTarget) -> DeviceID? = { target in
            Self.ownerKey(target, origin: origin).flatMap { self.owners[$0] }
        }
        let mine = candidates.filter { owner($0) == device }
        if mine.count == 1 { return .owned(mine[0]) }
        if mine.count > 1 { return .unproven }

        // Proven to run on another device: never this one's.
        let open = candidates.filter { owner($0) == nil }
        guard !open.isEmpty else { return .notHere }
        let unknown = open.filter { target in
            !(absences[Self.absenceKey(target, origin: origin)]?.contains { $0.deviceID == device && $0.until > now } ?? false)
        }
        guard !unknown.isEmpty else { return .unproven }

        let result = await challenge(unknown, proof: proof, origin: origin)
        if let proven = result.owner {
            // Without a logical device id the page id may name another device's app after a Metro
            // restart: such a proof holds for this answer only.
            if let key = Self.ownerKey(proven, origin: origin) { remember(owner: device, of: key) }
            return .owned(proven)
        }
        let until = clock.now.advanced(by: retryAfter)
        for target in unknown {
            remember(absenceOf: Self.absenceKey(target, origin: origin), on: device, until: until)
        }
        return .unproven
    }

    private struct ChallengeResult {
        var owner: MetroTarget?
        /// Ids of the targets whose app ran the marker write.
        var written: Set<String> = []
    }

    private func challenge(
        _ targets: [MetroTarget],
        proof: ReactNativeOwnershipProof,
        origin: String
    ) async -> ChallengeResult {
        let log: ReactNativeDeviceLog
        do {
            log = try await proof.openLog()
        } catch {
            ReactNativeLog.inspector.debug(
                "Ownership challenge without a device log device=\(proof.deviceID.rawValue, privacy: .private): \(String(describing: error), privacy: .private)"
            )
            return ChallengeResult()
        }
        let markers = Dictionary(uniqueKeysWithValues: targets.map { (ReactNativeOwnershipMarker.make(), $0) })
        let deviceID = proof.deviceID
        let marker = marker
        let deadline = deadline
        let rewrites = rewrites
        let clock = clock

        let result = await withTaskGroup(of: ChallengeEvent.self) { group -> ChallengeResult in
            // Watches the device's log for any marker.
            group.addTask {
                do {
                    for try await message in log.messages {
                        if let found = markers.keys.first(where: { message.contains($0) }) {
                            return .seen(found)
                        }
                    }
                } catch {
                    ReactNativeLog.inspector.debug(
                        "Ownership challenge log ended device=\(deviceID.rawValue, privacy: .private): \(String(describing: error), privacy: .private)"
                    )
                }
                return .logEnded
            }
            // Writes every marker, and again in case the log was not flowing yet.
            group.addTask {
                var written: Set<String> = []
                let start = clock.now
                for round in 0 ... rewrites.count {
                    if round > 0 {
                        do {
                            try await clock.sleep(until: start.advanced(by: rewrites[round - 1]))
                        } catch {
                            ReactNativeLog.inspector.debug("Ownership marker rewrite cancelled: \(String(describing: error), privacy: .private)")
                            return .written(written)
                        }
                    }
                    await withTaskGroup(of: (String, Bool).self) { writes in
                        for (text, target) in markers {
                            writes.addTask { (target.id, await marker.writeMarker(text, through: target, origin: origin)) }
                        }
                        for await (id, ok) in writes where ok { written.insert(id) }
                    }
                }
                return .written(written)
            }
            group.addTask {
                do {
                    try await clock.sleep(for: deadline)
                } catch {
                    // Cancelled because the challenge settled first.
                    ReactNativeLog.inspector.debug("Ownership challenge deadline cancelled: \(String(describing: error), privacy: .private)")
                }
                return .deadline
            }

            var result = ChallengeResult()
            var writesDone = false
            while let event = await group.next() {
                switch event {
                case let .seen(text):
                    // One device runs one instance of the app: the first marker seen settles it.
                    result.owner = markers[text]
                    if let owner = result.owner { result.written.insert(owner.id) }
                    group.cancelAll()
                    return result
                case let .written(ids):
                    result.written.formUnion(ids)
                    writesDone = true
                    if ids.isEmpty {
                        group.cancelAll()
                        return result
                    }
                case .logEnded, .deadline:
                    if !writesDone {
                        // Keep what was written so far meaning "could not run": the writes are cut off.
                        result.written = []
                    }
                    group.cancelAll()
                    return result
                }
            }
            return result
        }
        await log.close()
        ReactNativeLog.inspector.debug(
            "Ownership challenge device=\(proof.deviceID.rawValue, privacy: .private) candidates=\(targets.count, privacy: .public) written=\(result.written.count, privacy: .public) owned=\(result.owner != nil, privacy: .public)"
        )
        return result
    }

    private enum ChallengeEvent: Sendable {
        case seen(String)
        case written(Set<String>)
        case logEnded
        case deadline
    }

    private func remember(owner device: DeviceID, of key: String) {
        if owners[key] == nil { ownerOrder.append(key) }
        owners[key] = device
        absences.removeValue(forKey: key)
        while ownerOrder.count > capacity {
            owners.removeValue(forKey: ownerOrder.removeFirst())
        }
    }

    private func remember(absenceOf key: String, on device: DeviceID, until: ContinuousClock.Instant) {
        var list = (absences[key] ?? []).filter { $0.deviceID != device && $0.until > clock.now }
        list.append(Absence(deviceID: device, until: until))
        absences[key] = list
        if absences.count > capacity, let stale = absences.first(where: { $0.value.allSatisfy { $0.until <= clock.now } })?.key {
            absences.removeValue(forKey: stale)
        }
    }

    /// One app instance on one device as one Metro lists it: React Native's `logicalDeviceId`
    /// (stable across reloads, unique per device) under that Metro's origin.
    static func ownerKey(_ target: MetroTarget, origin: String) -> String? {
        target.logicalDeviceID.map { origin + "|" + $0 }
    }

    static func absenceKey(_ target: MetroTarget, origin: String) -> String {
        origin + "|" + target.instanceKey
    }

}
