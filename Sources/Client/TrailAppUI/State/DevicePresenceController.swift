import Foundation
import Observation
import TrailClient
import TrailLogging
import TrailMirror

/// Who else uses the device this mirror shows (another Trail Desktop, the CLI, an MCP server), as
/// the daemon pushes it (`deviceDrivers` topic). This app is left out. Follows only while a view
/// holds it (`follow()` in a `.task`), so nothing is read when no mirror shows.
@MainActor
@Observable
public final class DevicePresenceController {
    /// The other clients using the device, oldest first.
    public private(set) var drivers: [DeviceDriver] = []

    private let deviceID: String
    private let service: any DevicePresenceServicing
    /// Each client's shape and color, shared with the remote touches.
    public let appearances: DriverAppearanceRegistry
    /// The client whose touch came last, from the remote touches: the ring takes its color.
    @ObservationIgnored private let lastToucher: @MainActor () -> TrailClientAuthor?
    /// Told the instance ids of the other clients each time they change (none once following
    /// ends): the remote touches keep a client's cursor standing by only while it is here.
    @ObservationIgnored private let driversChanged: @MainActor (Set<String>) -> Void

    public init(
        deviceID: String,
        service: any DevicePresenceServicing,
        appearances: DriverAppearanceRegistry,
        lastToucher: @escaping @MainActor () -> TrailClientAuthor?,
        driversChanged: @escaping @MainActor (Set<String>) -> Void = { _ in }
    ) {
        self.driversChanged = driversChanged
        self.deviceID = deviceID
        self.service = service
        self.appearances = appearances
        self.lastToucher = lastToucher
    }

    /// The driver whose color the ring shows: the last client that touched, while it is still
    /// present; else the newest one present. Nil with nobody else here.
    public var lead: DeviceDriver? {
        let touched = lastToucher().map(\.instanceID)
        return drivers.first { $0.client.instanceID == touched } ?? drivers.last
    }

    /// The drivers with the lead first and the others after it in arrival order: the order the
    /// sentence and the legend say them in.
    public var leadFirstDrivers: [DeviceDriver] {
        guard let lead else { return [] }
        return [lead] + drivers.filter { $0.client.instanceID != lead.client.instanceID }
    }

    /// The ring's color: the lead's. Nil with nobody else here.
    public var ringColor: MirrorPlatformColor? {
        lead.flatMap { appearances.appearance(for: $0.client.instanceID)?.color }
    }

    /// Follows the device's drivers until the calling task is cancelled; then shows nobody.
    public func follow() async {
        defer {
            drivers = []
            driversChanged([])
        }
        let own = service.presenceInstanceID
        let stream = await service.observeDeviceDrivers(deviceID: deviceID)
        do {
            for try await observed in stream {
                guard case let .value(value) = observed else { continue }
                let others = value.excluding(instanceID: own)
                for driver in others { appearances.register(driver.client.instanceID) }
                drivers = others
                driversChanged(Set(others.map(\.client.instanceID)))
            }
        } catch {
            // The stream reconnects by itself; an end is a cancelled task or a gone daemon.
            AppUILog.presence.debug("Device presence observation ended \(error: error)")
        }
    }
}
