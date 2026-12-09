import Foundation
import Observation
import TrailLogging

/// The transient notice at the bottom of a physical device's canvas: "Cable connected" / "Cable
/// disconnected" with the cable icon, and a turn the device refused. A loose cable shows as
/// it happens. The Session moving to the route left is the mirror's own notice
/// ("Reconnecting over USB / Wi-Fi", `DeviceSurfaceNotice`).
///
/// The latest event replaces the previous one; each dismisses itself after `displayDuration`.
@MainActor
@Observable
public final class DeviceCableNoticeController {
    public struct Notice: Identifiable, Hashable {
        public enum Kind: Hashable {
            case cable(DeviceCableEvent.Kind)
            /// The device answered a turn without turning (a physical iPhone with its rotation lock on).
            case turnRefused
        }

        public let id: UInt64
        public let kind: Kind

        public var systemImage: String { kind == .turnRefused ? "lock.rotation" : "cable.connector.horizontal" }

        public var message: LocalizedStringResource {
            switch kind {
            case .cable(.connected): "device.cable.connected"
            case .cable(.disconnected): "device.cable.disconnected"
            case .turnRefused: "device.turn_refused.ios_device"
            }
        }
    }

    public static let displayDuration: Duration = .milliseconds(2500)

    public private(set) var current: Notice?

    @ObservationIgnored private var counter: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let displayDuration: Duration

    public init(displayDuration: Duration = DeviceCableNoticeController.displayDuration) {
        self.displayDuration = displayDuration
    }

    public func report(_ event: DeviceCableEvent) {
        show(.cable(event.kind))
    }

    /// The turn the user asked for did not happen; the mirror already went back.
    public func reportTurnRefused() {
        show(.turnRefused)
    }

    private func show(_ kind: Notice.Kind) {
        task?.cancel()
        counter &+= 1
        let notice = Notice(id: counter, kind: kind)
        current = notice
        task = Task { [weak self, displayDuration] in
            do {
                try await Task.sleep(for: displayDuration)
            } catch {
                AppUILog.state.debug("Cable notice wait cancelled: a newer event replaced it")
                return
            }
            guard let self, current?.id == notice.id else { return }
            current = nil
        }
    }

    public func dismiss() {
        task?.cancel()
        current = nil
    }

    /// The current notice as the canvas's toast; this controller times it.
    public var toast: CanvasToast? {
        guard let current else { return nil }
        return CanvasToast(
            id: "cable-\(current.id)",
            leading: .symbol(current.systemImage),
            title: current.message,
            lifetime: nil
        ) { [weak self] in
            guard self?.current?.id == current.id else { return }
            self?.dismiss()
        }
    }
}
