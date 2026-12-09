import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient canonical accessibility tree (protocol 1.62)")
struct TrailClientAccessibilitySemanticFlagsTests {
    private static func tree(elements: String, elementCount: Int) throws -> AccessibilityTreeResult {
        let json = Data("""
        {"deviceId":"android-emulator:Pixel","sessionId":"s","generation":1,
        "schemaVersion":1,"platform":"android","applicationId":"com.trail.sample","detail":"standard",
        "screen":{"width":400,"height":800},
        "observedTraits":["checkable","checked","disabled","secure"],
        "elementCount":\(elementCount),
        "elements":[\(elements)],
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"c"}}
        """.utf8)
        return try GeneratedModelMapper.accessibilityTree(JSONDecoder().decode(
            Components.Schemas.AccessibilityTreeResponse.self,
            from: json
        ))
    }

    @Test("Nested elements, traits and reading order come through; absent keys stay absent")
    func nestedTree() throws {
        let result = try Self.tree(elements: """
        {"id":"e0","role":"group","readingOrder":1,"children":[
          {"id":"e1","role":"switch","label":"Wi-Fi","traits":["checkable","checked"],"readingOrder":2},
          {"id":"e2","role":"text","label":"12:30","applicationId":"com.android.systemui","readingOrder":3}
        ]}
        """, elementCount: 3)
        #expect(result.platform == "android")
        #expect(result.elements.count == 1)
        let flat = result.flattenedElements
        #expect(flat.map(\.id) == ["e0", "e1", "e2"])
        #expect(flat[1].traits == ["checkable", "checked"])
        #expect(flat[0].traits.isEmpty)
        #expect(flat[2].applicationID == "com.android.systemui")
        #expect(flat.map(\.readingOrder) == [1, 2, 3])
        #expect(result.geometry == nil)
        #expect(result.observedTraits.contains("checked"))
    }

    @Test("An element count that does not match the elements is rejected")
    func elementCountMustMatch() {
        let failure = #expect(throws: TrailClientError.self) {
            _ = try Self.tree(elements: #"{"id":"e0","role":"group"}"#, elementCount: 2)
        }
        #expect(failure?.code == .protocolMismatch)
        #expect(failure?.details.map(\.value) == ["accessibilityTree.elementCount"])
    }

    @Test("Encoding leaves out empty traits and children")
    func encodingOmitsEmpty() throws {
        let element = AccessibilityTreeElement(id: "e0", role: .text, label: "Hi")
        let json = String(decoding: try JSONEncoder().encode(element), as: UTF8.self)
        #expect(!json.contains("traits"))
        #expect(!json.contains("children"))
    }
}
