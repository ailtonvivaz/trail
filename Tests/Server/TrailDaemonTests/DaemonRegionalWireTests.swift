import Foundation
import Testing
import TrailRuntime
import TrailTools
@testable import TrailDaemon

@Suite("Daemon regional wire")
struct DaemonRegionalWireTests {
    private static let deviceID = try! DeviceID(
        namespace: .iOSSimulator,
        nativeIdentifier: "3A18E1AA-E329-473A-84FE-742289A28408"
    )

    @Test("The tool capabilities list the regional capability")
    func listsRegionalCapability() throws {
        let report = ToolCapabilityReport(
            providerID: "ios-simulator-tools",
            deviceID: Self.deviceID,
            sessionID: "session-1",
            generation: 1,
            capabilities: [
                ToolCapabilityAvailability(id: .clipboard, status: .ready),
                ToolCapabilityAvailability(id: .regional, status: .ready),
            ]
        )
        let current = try DaemonWireMapper.toolCapabilities(
            report, correlationID: "c", protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(current.capabilities.map(\.capabilityId) == [.clipboard, .regional])
    }

    @Test("A wire change set becomes the core's; a zone with neither value is refused")
    func decodesChanges() throws {
        let customTime = Date(timeIntervalSince1970: 1_798_148_460)
        let changes = try DaemonWireMapper.regionalChanges(.init(
            languages: ["pt-BR"],
            timeZone: .init(automatic: true),
            clock: .init(mode: .statusBar, customTime: customTime)
        ))
        #expect(changes == RegionalChanges(
            languages: ["pt-BR"],
            timeZone: .automatic,
            clock: try RegionalClock(mode: .statusBar, customTime: customTime)
        ))
        #expect(throws: TrailError.self) {
            _ = try DaemonWireMapper.regionalChanges(.init(timeZone: .init()))
        }
        #expect(throws: TrailError.self) {
            _ = try DaemonWireMapper.regionalChanges(.init(clock: .init(mode: .statusBar)))
        }
    }

    @Test("A preview answers with no receipt; an apply carries one")
    func previewHasNoReceipt() throws {
        let settings = RegionalSettings(
            languages: ["en-US"],
            region: "US",
            timeZone: .automatic,
            effectiveTimeZone: "America/Sao_Paulo",
            clock: .automatic,
            deviceTime: Date(timeIntervalSince1970: 0),
            capabilities: .iOSSimulator
        )
        let preview = try DaemonWireMapper.regionalPreviewResponse(
            RegionalPreviewResult(
                deviceID: Self.deviceID,
                sessionID: "session-1",
                generation: 1,
                settings: settings,
                pending: RegionalChanges(region: "BR"),
                effect: RegionalEffect(restartsHomeScreen: true, relaunchesApplication: true)
            ),
            correlationID: "c",
            protocolVersion: ProtocolVersion(major: 0, minor: 1)
        )
        #expect(preview.receipt == nil)
        #expect(preview.pending.region == "BR")
        #expect(preview.effect.restartsHomeScreen)
        #expect(preview.settings.timeZone.automatic == true)
        #expect(preview.settings.capabilities.timeModes == [.automatic, .statusBar])
        #expect(preview.settings.capabilities.homeScreenRestartFields == [.languages, .region, .timeZone])
        #expect(preview.settings.capabilities.applicationRelaunchFields == [.languages, .region, .timeZone, .applicationTime])
    }

    private static func settings(_ capabilities: RegionalCapabilities) -> RegionalSettings {
        RegionalSettings(
            languages: ["en-US"],
            region: "US",
            timeZone: .automatic,
            effectiveTimeZone: "America/Sao_Paulo",
            clock: .automatic,
            deviceTime: Date(timeIntervalSince1970: 0),
            capabilities: capabilities
        )
    }

    @Test("capabilities.supported crosses the wire")
    func supportedCrossesTheWire() throws {
        let capabilities = RegionalCapabilities.androidEmulator
            .with(supported: RegionalSupport(languages: ["en"], regions: ["US"], timeZones: ["UTC"]))
        let wire = try DaemonWireMapper.regionalSettings(Self.settings(capabilities))
        #expect(wire.capabilities.supported?.languages == ["en"])
    }

    @Test("capabilities.readOnlyFields crosses the wire")
    func readOnlyFieldsCrossTheWire() throws {
        let after = try DaemonWireMapper.regionalSettings(Self.settings(.iOSDevice))
        let simulator = try DaemonWireMapper.regionalSettings(Self.settings(.iOSSimulator))
        #expect(after.capabilities.readOnlyFields == [.timeZone])
        #expect(simulator.capabilities.readOnlyFields == [])
    }

    @Test("Physical-device platforms cross the wire")
    func physicalPlatforms() throws {
        #expect(
            try DaemonWireMapper.regionalSettings(Self.settings(.androidDevice))
                .capabilities.platform == .androidDevice
        )
        #expect(
            try DaemonWireMapper.regionalSettings(Self.settings(.iOSDevice))
                .capabilities.platform == .iOSDevice
        )
    }
}
