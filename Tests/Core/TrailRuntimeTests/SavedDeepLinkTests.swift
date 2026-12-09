import Foundation
import Testing

@testable import TrailRuntime

@Suite("Saved deep-link models")
struct SavedDeepLinkTests {
    @Test("accepts a named absolute custom-scheme URL")
    func validModel() throws {
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let url = try #require(URL(string: "trail-sample://profile/42?source=test"))
        let link = try SavedDeepLink(
            id: "dl_0123456789abcdef",
            applicationID: "dev.trail.Sample",
            name: "Profile",
            url: url,
            createdAt: createdAt
        )

        #expect(link.id == "dl_0123456789abcdef")
        #expect(link.applicationID == "dev.trail.Sample")
        #expect(link.name == "Profile")
        #expect(link.url == url)
        #expect(link.createdAt == createdAt)
    }

    @Test(
        "rejects invalid identifiers",
        arguments: ["", " leading", "trailing ", "../escape", "id.with.dot", "💥"]
    )
    func invalidIdentifiers(id: String) throws {
        let url = try #require(URL(string: "sample://home"))
        #expect(throws: TrailError.self) {
            try SavedDeepLink(
                id: id,
                applicationID: "dev.trail.Sample",
                name: "Home",
                url: url,
                createdAt: Date(timeIntervalSince1970: 1)
            )
        }
    }

    @Test("rejects a relative URL")
    func relativeURL() throws {
        let url = try #require(URL(string: "profile/42"))
        #expect(throws: TrailError.self) {
            try SavedDeepLink(
                id: "dl_valid",
                applicationID: "dev.trail.Sample",
                name: "Profile",
                url: url,
                createdAt: Date(timeIntervalSince1970: 1)
            )
        }
    }

    @Test("rejects non-canonical application IDs and names")
    func canonicalStrings() throws {
        let url = try #require(URL(string: "sample://home"))
        #expect(throws: TrailError.self) {
            try SavedDeepLink(
                id: "dl_valid",
                applicationID: " dev.trail.Sample",
                name: "Home",
                url: url,
                createdAt: Date(timeIntervalSince1970: 1)
            )
        }
        #expect(throws: TrailError.self) {
            try SavedDeepLink(
                id: "dl_valid",
                applicationID: "dev.trail.Sample",
                name: " ",
                url: url,
                createdAt: Date(timeIntervalSince1970: 1)
            )
        }
    }

    @Test("collection enforces one application namespace and unique IDs")
    func collectionInvariants() throws {
        let first = try makeLink(id: "dl_first", applicationID: "dev.trail.One")
        let secondApplication = try makeLink(
            id: "dl_second",
            applicationID: "dev.trail.Two"
        )

        #expect(throws: TrailError.self) {
            try SavedDeepLinkCollection(
                applicationID: "dev.trail.One",
                links: [first, secondApplication]
            )
        }
        #expect(throws: TrailError.self) {
            try SavedDeepLinkCollection(
                applicationID: "dev.trail.One",
                links: [first, first]
            )
        }
    }

    @Test("decoding cannot bypass model invariants")
    func decodingValidates() throws {
        let payload = Data(
            """
            {
              "id": "../unsafe",
              "applicationId": "dev.trail.Sample",
              "name": "Home",
              "url": "sample://home",
              "createdAt": 0
            }
            """.utf8
        )

        #expect(throws: TrailError.self) {
            try JSONDecoder().decode(SavedDeepLink.self, from: payload)
        }
    }

    private func makeLink(id: String, applicationID: String) throws -> SavedDeepLink {
        try SavedDeepLink(
            id: id,
            applicationID: applicationID,
            name: "Home",
            url: #require(URL(string: "sample://home")),
            createdAt: Date(timeIntervalSince1970: 1)
        )
    }
}
