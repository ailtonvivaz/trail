import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

struct ToolsetsWireMapperTests {
    @Test("Raw values match the wire ids")
    func rawValues() {
        #expect(TrailToolset.allCases.map(\.rawValue) == [
            "basic", "device", "inspector", "screen-reader", "location-camera",
            "network", "logs", "capture", "advanced",
        ])
    }

    @Test("Settings always contain basic")
    func basicFixed() {
        #expect(TrailToolsetSettings(enabled: [.logs]).enabled == [.basic, .logs])
        #expect(TrailToolsetSettings.default.enabled == [.basic])
    }

    @Test("Ids go out in catalog order with basic forced in")
    func idsOut() {
        #expect(ToolsetsWireMapper.ids([.advanced, .device]) == ["basic", "device", "advanced"])
    }

    @Test("A response maps to settings and skips ids this client does not know")
    func settingsIn() {
        let response = Components.Schemas.ToolsetsResponse(
            enabled: ["device", "screen-reader", "future-thing"],
            metadata: .init(
                protocolVersion: .init(
                    major: Int(TrailProtocolVersion.current.major),
                    minor: Int(TrailProtocolVersion.current.minor)
                ),
                correlationId: "c"
            )
        )
        #expect(ToolsetsWireMapper.settings(response).enabled == [.basic, .device, .screenReader])
    }
}
