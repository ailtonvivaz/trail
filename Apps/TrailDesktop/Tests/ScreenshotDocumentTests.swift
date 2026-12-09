import Foundation
import Testing
import UniformTypeIdentifiers
@testable import TrailDesktop

@Suite("Screenshot document")
struct ScreenshotDocumentTests {
    @Test("The document advertises PNG and preserves its bytes")
    func preservesPNG() {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let document = ScreenshotDocument(png: png)

        #expect(ScreenshotDocument.readableContentTypes == [.png])
        #expect(document.png == png)
    }

    @Test("Suggested names are stable and safe for filesystem paths")
    func safeSuggestedFilename() {
        let capturedAt = Date(timeIntervalSince1970: 1_786_003_845)

        let filename = ScreenshotDocument.suggestedFilename(
            deviceName: "  iPhone 17 Pro / QA:Primary  ",
            capturedAt: capturedAt
        )

        #expect(filename == "Trail-iPhone-17-Pro-QA-Primary-2026-08-06-081045Z.png")
        #expect(!filename.contains("/"))
        #expect(!filename.contains(":"))
    }

    @Test("An empty or unsafe device name does not create an empty path component")
    func emptyDeviceName() {
        let capturedAt = Date(timeIntervalSince1970: 1_786_003_845)

        let filename = ScreenshotDocument.suggestedFilename(
            deviceName: " ../: ",
            capturedAt: capturedAt
        )

        #expect(filename == "Trail-2026-08-06-081045Z.png")
    }

    @Test("Every request advances even when the captured PNG is identical")
    func identicalCapturesAdvanceRevision() {
        var sequence = ScreenshotExportRequestSequence()
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let capturedAt = Date(timeIntervalSince1970: 1_786_003_845)

        let first = sequence.next(png: png, deviceName: "iPhone", capturedAt: capturedAt)
        let second = sequence.next(png: png, deviceName: "iPhone", capturedAt: capturedAt)

        #expect(first.document == second.document)
        #expect(first.suggestedFilename == second.suggestedFilename)
        #expect(first.revision == 1)
        #expect(second.revision == 2)
        #expect(first.id != second.id)
        #expect(sequence.revision == 2)
    }
}
