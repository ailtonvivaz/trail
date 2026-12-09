import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient accessibility settings mapping")
struct TrailClientAccessibilitySettingsMappingTests {
    @Test("An Android catalog without iOS-only keys decodes with its raw platform steps")
    func androidCatalog() throws {
        let result = try GeneratedModelMapper.accessibilitySettings(decode(response(
            catalog: """
            {"key":"appearance","kind":"choice","acceptedValues":["light","dark"]},
            {"key":"text-size","kind":"choice","acceptedValues":["0.85x","1x","1.6x","2x"]},
            {"key":"display-size","kind":"choice","acceptedValues":["356","420","460"]},
            {"key":"increase-contrast","kind":"toggle","acceptedValues":["on","off"]},
            {"key":"invert-colors","kind":"toggle","acceptedValues":["on","off"]}
            """,
            settings: """
            {"key":"appearance","value":"dark","supported":true},
            {"key":"text-size","value":"1.6x","supported":true},
            {"key":"display-size","value":"420","supported":true},
            {"key":"increase-contrast","value":"off","supported":true},
            {"key":"invert-colors","value":"on","supported":true}
            """
        )))

        #expect(result.catalog.map(\.key) == [
            .appearance, .textSize, .displaySize, .increaseContrast, .invertColors,
        ])
        #expect(result.settings.first { $0.key == .textSize }?.value == "1.6x")
    }

    @Test("A fast read reports the catalog's fast keys only")
    func fastRead() throws {
        let result = try GeneratedModelMapper.accessibilitySettings(decode(response(
            mode: "fast",
            catalog: """
            {"key":"appearance","kind":"choice","acceptedValues":["light","dark"]},
            {"key":"text-size","kind":"choice","acceptedValues":["L","XL"]},
            {"key":"bold-text","kind":"toggle","acceptedValues":["on","off"]}
            """,
            settings: """
            {"key":"appearance","value":"light","supported":true},
            {"key":"text-size","value":"L","supported":true}
            """
        )))

        #expect(result.settings.map(\.key) == [.appearance, .textSize])
    }

    @Test("A catalog out of canonical order, or a value outside its steps, is refused")
    func refusesInvalidCatalog() throws {
        let outOfOrder = try decode(response(
            catalog: """
            {"key":"invert-colors","kind":"toggle","acceptedValues":["on","off"]},
            {"key":"appearance","kind":"choice","acceptedValues":["light","dark"]}
            """,
            settings: """
            {"key":"invert-colors","value":"on","supported":true},
            {"key":"appearance","value":"dark","supported":true}
            """
        ))
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.accessibilitySettings(outOfOrder)
        }

        let offStep = try decode(response(
            catalog: """
            {"key":"text-size","kind":"choice","acceptedValues":["L","XL"]}
            """,
            settings: """
            {"key":"text-size","value":"large","supported":true}
            """
        ))
        #expect(throws: TrailClientError.self) {
            _ = try GeneratedModelMapper.accessibilitySettings(offStep)
        }
    }


    private func response(mode: String = "full", catalog: String, settings: String) -> String {
        """
        {"deviceId":"android:Pixel_API_36","sessionId":"s","generation":1,"mode":"\(mode)",
        "catalog":[\(catalog)],"settings":[\(settings)],
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"c"}}
        """
    }

    private func decode(_ json: String) throws -> Components.Schemas.AccessibilitySettingsResponse {
        try JSONDecoder().decode(
            Components.Schemas.AccessibilitySettingsResponse.self,
            from: Data(json.utf8)
        )
    }
}
