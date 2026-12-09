import Foundation
import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

extension IOSDeviceToolsLog {
    static let screenReader = TrailLogger(.ios, "screen-reader")
}

/// One multi-touch HID frame of a VoiceOver gesture and how long to hold before the next frame.
struct IOSDeviceTouchFrame: Sendable, Equatable {
    let contacts: [IOSDeviceTouchContact]
    let hold: Duration

    init(contacts: [IOSDeviceTouchContact], hold: Duration) {
        self.contacts = contacts
        self.hold = hold
    }
}

/// Sends one multi-touch HID frame; a seam so gesture execution is tested without a real device.
protocol IOSDeviceMultiTouchSending: Sendable {
    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws
}

/// The one VoiceOver touch gesture left on a physical iPhone: exploring a point with a finger tap (iOS 27 and later;
/// on iOS 26 host touches do not reach VoiceOver). The 16 commands go through the keyboard (`IOSDeviceVoiceOverKeys`).
enum IOSDeviceVoiceOverGestures {
    private static let firstContactID: UInt8 = 2
    private static let releaseHold: Duration = .milliseconds(30)
    private static let singleTapDownHold: Duration = .milliseconds(30)

    /// Pure HID frames for exploring a normalized point with a single finger tap.
    static func frames(forExplorePoint point: NormalizedPoint) -> [IOSDeviceTouchFrame] {
        let panel = IOSDevicePanelPoint(normalized: point)
        return [
            IOSDeviceTouchFrame(
                contacts: [IOSDeviceTouchContact(id: firstContactID, touching: true, point: panel)],
                hold: singleTapDownHold
            ),
            IOSDeviceTouchFrame(
                contacts: [IOSDeviceTouchContact(id: firstContactID, touching: false, point: panel)],
                hold: releaseHold
            ),
        ]
    }

    /// Sends `frames` in order; if a send, pause, or cancellation interrupts while contacts are down,
    /// sends a best-effort release frame for active contacts before rethrowing.
    static func perform(
        frames: [IOSDeviceTouchFrame],
        using sender: any IOSDeviceMultiTouchSending,
        pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws {
        var active: [IOSDeviceTouchContact] = []
        do {
            for frame in frames {
                try Task.checkCancellation()
                try await sender.sendTouchContacts(frame.contacts)
                for contact in frame.contacts {
                    if contact.touching {
                        if let index = active.firstIndex(where: { $0.id == contact.id }) {
                            active[index] = contact
                        } else {
                            active.append(contact)
                        }
                    } else {
                        active.removeAll { $0.id == contact.id }
                    }
                }
                if frame.hold > .zero {
                    try await pause(frame.hold)
                }
            }
        } catch {
            if !active.isEmpty {
                let release = active.map { IOSDeviceTouchContact(id: $0.id, touching: false, point: $0.point) }
                do {
                    try await sender.sendTouchContacts(release)
                } catch let releaseError {
                    IOSDeviceToolsLog.screenReader.debug(
                        "physical device voiceover gesture release after cut gesture failed",
                        ["error.type": .type(of: releaseError), "error": .error(releaseError)]
                    )
                }
            }
            throw error
        }
    }
}
