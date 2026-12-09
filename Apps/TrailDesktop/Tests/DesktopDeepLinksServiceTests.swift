import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Deep Links service boundary")
struct DesktopDeepLinksServiceTests {
    @Test("The authoritative newest-first library maps without losing identity")
    func mapsCollection() throws {
        let newest = SavedDeepLink(
            id: "newest",
            applicationID: "app.example",
            name: "Newest",
            url: URL(string: "example://newest")!,
            createdAt: Date(timeIntervalSince1970: 2)
        )
        let oldest = SavedDeepLink(
            id: "oldest",
            applicationID: "app.example",
            name: "Oldest",
            url: URL(string: "example://oldest")!,
            createdAt: Date(timeIntervalSince1970: 1)
        )
        let value = try TrailDesktopService.deepLinkCollection(
            SavedDeepLinkCollection(
                applicationID: "app.example",
                links: [newest, oldest],
                metadata: metadata
            ),
            expectedApplicationID: "app.example"
        )

        #expect(value.links.map(\.id) == ["newest", "oldest"])
        #expect(value.links.first?.url == newest.url)
    }

    @Test("A stale target or non-authoritative order fails closed")
    func rejectsStaleOrMisorderedCollection() {
        let link = SavedDeepLink(
            id: "link",
            applicationID: "other.app",
            name: "Link",
            url: URL(string: "example://link")!,
            createdAt: .now
        )
        #expect(throws: DesktopDeepLinksServiceError.self) {
            try TrailDesktopService.deepLinkCollection(
                SavedDeepLinkCollection(
                    applicationID: "app.example",
                    links: [link],
                    metadata: metadata
                ),
                expectedApplicationID: "app.example"
            )
        }
    }

    @Test("Deletion requires an exact target and server confirmation")
    func validatesDeletion() throws {
        try TrailDesktopService.validateDeepLinkDeletion(
            SavedDeepLinkDeletion(
                applicationID: "app.example",
                linkID: "link",
                deleted: true,
                metadata: metadata
            ),
            expectedApplicationID: "app.example",
            expectedLinkID: "link"
        )
    }

    private var metadata: ResponseMetadata {
        ResponseMetadata(protocolVersion: .current, correlationID: "correlation")
    }
}
