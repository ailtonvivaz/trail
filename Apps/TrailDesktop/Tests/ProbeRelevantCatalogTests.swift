import Foundation
import Testing
@testable import TrailDesktop

@Suite("The catalog as the host readiness probe depends on it")
struct ProbeRelevantCatalogTests {
    private static func catalog(
        activeOperations: Int,
        clientActive: Bool = true,
        requested: Bool = true,
        state: DesktopDeviceState = .started
    ) -> DesktopDeviceCatalog {
        var device = DesktopDevice(
            id: "android-device:moto",
            reference: "moto",
            platform: .android,
            name: "moto g54",
            runtime: nil,
            state: state,
            readiness: .ready,
            diagnosticCode: nil,
            isPhysical: true
        )
        device.usage = DesktopDeviceUsage(
            state: requested ? .inUse : .free,
            requested: requested,
            activeOperations: activeOperations,
            clients: [DesktopDeviceUsageClient(kind: .desktop, instanceID: "one", active: clientActive)]
        )
        return DesktopDeviceCatalog(devices: [device], diagnostics: [])
    }

    @Test("A push that only moved the count of running operations is the same catalog")
    func operationCountIsIgnored() {
        #expect(Self.catalog(activeOperations: 1).probeRelevant == Self.catalog(activeOperations: 2).probeRelevant)
        #expect(
            Self.catalog(activeOperations: 1).probeRelevant
                == Self.catalog(activeOperations: 0, clientActive: false).probeRelevant
        )
    }

    @Test("Use and state still count")
    func useAndStateCount() {
        let base = Self.catalog(activeOperations: 1).probeRelevant
        #expect(base != Self.catalog(activeOperations: 1, requested: false).probeRelevant)
        #expect(base != Self.catalog(activeOperations: 1, state: .unavailable).probeRelevant)
    }
}
