import AppKit
import Foundation
import Testing
@testable import TrailDesktop

@Suite("Network body content")
struct NetworkBodyContentTests {
    @Test("JSON is formatted with sorted keys")
    func json() {
        guard case let .text(text) = NetworkBodyContent(data: Data(#"{"b":1,"a":"x/y"}"#.utf8), mediaType: "application/json") else {
            Issue.record("expected text")
            return
        }
        #expect(text == "{\n  \"a\" : \"x/y\",\n  \"b\" : 1\n}")
    }

    @Test("Text stays as sent; an unknown type with control bytes is binary")
    func textAndBinary() {
        guard case let .text(html) = NetworkBodyContent(data: Data("<p>hi</p>".utf8), mediaType: "text/html") else {
            Issue.record("expected text")
            return
        }
        #expect(html == "<p>hi</p>")
        guard case .binary = NetworkBodyContent(data: Data([0x00, 0x01, 0x02]), mediaType: "application/octet-stream") else {
            Issue.record("expected binary")
            return
        }
    }

    @Test("An empty body says so; a PNG is an image")
    func emptyAndImage() throws {
        guard case .empty = NetworkBodyContent(data: Data(), mediaType: "application/json") else {
            Issue.record("expected empty")
            return
        }
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.red.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        guard case .image = NetworkBodyContent(data: png, mediaType: "image/png") else {
            Issue.record("expected image")
            return
        }
    }
}
