import Darwin
import Foundation
import Synchronization
import TrailRuntime
import XPC

/// Wire vocabulary of the guest universal HID service's `connectedServices` listing.
///
/// A `dtuhidd` touch names its touchscreen by `target`. Each touchscreen is listed as a
/// digitizer-page record (page 0x0D, usage 0x04) whose `_ServiceID` is `0x100 | screenID`, the
/// panel's CoreSimulator screen ID, beside its `displayUUID` (iPhone Duo: cover `LCD` 0x101,
/// inner `LCD-1` 0x103, `Resizable` 0x105), so `target = _ServiceID & 0xFF`. Target `0` is the
/// main-screen alias. Shapes derived from idb's
/// `FBSimulatorControl/CoreDevice/SimulatorTouchscreenProtocol.swift` (MIT, Meta).
enum IOSSimulatorTouchscreenWire {
    static let service = "com.apple.coredevice.feature.remote.universalhidservice"
    static let mainScreenAlias: UInt64 = 0

    private static let touchscreenNamespace: UInt64 = 0x100
    private static let maximumServices = 256

    static func connectedServicesRequest() -> xpc_object_t {
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(payload, "connectedServices", xpc_dictionary_create(nil, nil, 0))
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(message, "isBarrier", false)
        xpc_dictionary_set_value(message, "payload", payload)
        return message
    }

    /// The explicit touch targets of every listed touchscreen; keyboards, buttons and other HID
    /// services beside them are skipped.
    static func targets(from reply: xpc_object_t) throws -> Set<UInt64> {
        guard xpc_get_type(reply) == XPC_TYPE_DICTIONARY,
              let services = xpc_dictionary_get_value(reply, "connectedServices"),
              xpc_get_type(services) == XPC_TYPE_ARRAY
        else {
            throw malformed("The HID service listing has no connected services.")
        }
        let count = xpc_array_get_count(services)
        guard count <= maximumServices else {
            throw malformed("The HID service listing is too large.")
        }
        var targets: Set<UInt64> = []
        for index in 0 ..< count {
            let service = xpc_array_get_value(services, index)
            guard xpc_get_type(service) == XPC_TYPE_DICTIONARY,
                  unsigned(service, "PrimaryUsagePage") == 0x0D,
                  unsigned(service, "PrimaryUsage") == 0x04
            else { continue }
            guard let serviceID = unsigned(service, "_ServiceID"),
                  serviceID & ~0xFF == touchscreenNamespace,
                  serviceID & 0xFF != mainScreenAlias
            else {
                throw malformed("A listed touchscreen has no explicit target.")
            }
            guard targets.insert(serviceID & 0xFF).inserted else {
                throw malformed("Two touchscreens share one target.")
            }
        }
        return targets
    }

    /// The `_ServiceID` of the touchscreen a touch `target` names; the main-screen alias is `0x101`.
    static func touchscreenServiceID(target: UInt64) -> UInt64 {
        touchscreenNamespace | (target == mainScreenAlias ? 1 : target)
    }

    /// One finger of a 0x09 report: `id` is the stream's finger identifier (0...9), `touching` is
    /// false on the report that lifts it.
    struct ReportContact: Sendable, Equatable {
        let id: UInt8
        let point: CGPoint
        let touching: Bool
    }

    /// The 58 bytes of a digitizer report 0x09 for `contacts.count` (1...5) contacts, normalized
    /// in the digitizer's native space.
    ///
    /// Layout (measured in MT0): `[0]=0x09 [1]=count [2]=0x05`; contact `i` at `3 + 5i` is
    /// `0xC0 | id` while it touches (the bare `id` on the report that lifts it) then x, y as u16 LE
    /// over `0...65535`; `[40 + i]` repeats `id`; a 6-byte LE timestamp at 44. `id` is the contact
    /// identifier itself (`DigitizerContactIdentifiers`, `1...10`: VoiceOver ignores ids above 18,
    /// and the guest drops those above 30); a finger keeps its id for as long as it is down.
    static func contactsReportBytes(contacts: [ReportContact], timestamp: UInt64) -> [UInt8] {
        precondition((1 ... 5).contains(contacts.count), "A report carries 1...5 contacts.")
        var report = [UInt8](repeating: 0, count: 58)
        report[0] = 0x09
        report[1] = UInt8(contacts.count)
        report[2] = 0x05
        for (index, contact) in contacts.enumerated() {
            let identifier = contact.id
            let slot = 3 + 5 * index
            report[slot] = contact.touching ? (0xC0 | identifier) : identifier
            let x = UInt16((min(max(Double(contact.point.x), 0), 1) * 65535).rounded())
            let y = UInt16((min(max(Double(contact.point.y), 0), 1) * 65535).rounded())
            report[slot + 1] = UInt8(x & 0xFF)
            report[slot + 2] = UInt8(x >> 8)
            report[slot + 3] = UInt8(y & 0xFF)
            report[slot + 4] = UInt8(y >> 8)
            report[40 + index] = identifier
        }
        var remaining = timestamp
        for byte in 0 ..< 6 {
            report[44 + byte] = UInt8(remaining & 0xFF)
            remaining >>= 8
        }
        return report
    }

    /// One `send` request carrying the report of `contactsReportBytes`.
    static func contactsReport(
        contacts: [ReportContact],
        serviceID: UInt64
    ) -> xpc_object_t {
        let report = contactsReportBytes(contacts: contacts, timestamp: mach_absolute_time())
        let tuple = xpc_dictionary_create(nil, nil, 0)
        report.withUnsafeBytes { xpc_dictionary_set_data(tuple, "_0", $0.baseAddress!, $0.count) }
        xpc_dictionary_set_uint64(tuple, "_1", serviceID)
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(payload, "send", tuple)
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "featureIdentifier", service)
        xpc_dictionary_set_string(message, "messageType", "Request")
        xpc_dictionary_set_value(message, "payload", payload)
        return message
    }

    /// The target that names a panel's touchscreen, or nil for an identity outside the namespace.
    static func target(screenID: Int) -> UInt64? {
        guard let identifier = UInt64(exactly: screenID),
              (1 ... 0xFF).contains(identifier)
        else { return nil }
        return identifier
    }

    private static func unsigned(_ dictionary: xpc_object_t, _ key: String) -> UInt64? {
        guard let value = xpc_dictionary_get_value(dictionary, key) else { return nil }
        let type = xpc_get_type(value)
        if type == XPC_TYPE_UINT64 { return xpc_uint64_get_value(value) }
        if type == XPC_TYPE_INT64 { return UInt64(exactly: xpc_int64_get_value(value)) }
        return nil
    }

    private static func malformed(_ message: String) -> TrailError {
        TrailError(code: .protocolMismatch, message: message)
    }
}

/// Session-held listing of a multi-panel simulator's touchscreens.
///
/// Listed once per Session connection; a panel that is not in the cached listing re-lists once
/// before the touch is refused, so a touch never lands on a guessed touchscreen.
final class IOSSimulatorTouchscreenDirectory: Sendable {
    private let channel: any IOSSimulatorDTUHIDChannel
    private let timeoutNanoseconds: UInt64
    private let listed = Mutex<Set<UInt64>?>(nil)

    init(channel: any IOSSimulatorDTUHIDChannel, timeoutNanoseconds: UInt64) {
        self.channel = channel
        self.timeoutNanoseconds = timeoutNanoseconds
    }

    func prepare() async throws {
        if listed.withLock({ $0 != nil }) { return }
        _ = try await refresh()
    }

    func target(screenID: Int) async throws -> UInt64 {
        guard let target = IOSSimulatorTouchscreenWire.target(screenID: screenID) else {
            throw TrailError(
                code: .protocolMismatch,
                message: "The lit panel has no touchscreen identity.",
                details: [.init(key: "screenId", value: String(screenID))]
            )
        }
        if listed.withLock({ $0?.contains(target) == true }) { return target }
        let refreshed = try await refresh()
        guard refreshed.contains(target) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The lit panel's touchscreen is not connected.",
                retryable: true,
                details: [
                    .init(key: "cause", value: "touchscreen_unlisted"),
                    .init(key: "screenId", value: String(screenID)),
                    .init(key: "listed", value: refreshed.sorted().map(String.init).joined(separator: ",")),
                ]
            )
        }
        return target
    }

    func close() {
        channel.cancel()
    }

    private func refresh() async throws -> Set<UInt64> {
        let targets = try await channel.request(
            IOSSimulatorTouchscreenWire.connectedServicesRequest(),
            timeoutNanoseconds: timeoutNanoseconds
        ) { reply in
            try IOSSimulatorTouchscreenWire.targets(from: reply)
        }
        listed.withLock { $0 = targets }
        IOSSimulatorLog.runtime.debug(
            "dtuhidd touchscreens listed targets=\(targets.sorted().map(String.init).joined(separator: ","), privacy: .private)"
        )
        return targets
    }
}
