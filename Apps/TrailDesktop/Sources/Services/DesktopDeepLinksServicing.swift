import Foundation
import TrailClient

protocol DesktopDeepLinksServicing: Sendable {
    func deepLinksCapability(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinksCapability

    func listDeepLinks(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinkCollection

    func saveDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL,
        name: String
    ) async throws -> DesktopSavedDeepLink

    func deleteDeepLink(
        target: DesktopDeepLinksTarget,
        id: String
    ) async throws

    func openDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL
    ) async throws

    /// The application's saved Deep Links as the daemon follows them (`deepLinks` observation
    /// topic): every link saved or deleted through Trail by anyone. A failed reading
    /// is a `.failure` element, not the end.
    func observeDeepLinks(
        target: DesktopDeepLinksTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error>
}

extension DesktopDeepLinksServicing {
    /// Services without the observation channel: one reading, then the end. Never a timer.
    func observeDeepLinks(
        target: DesktopDeepLinksTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.value(.success(try await service.listDeepLinks(target: target))))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Deep Links reading cancelled")
                } catch {
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopDeepLinksServicing {
    func deepLinksCapability(
        target _: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinksCapability {
        let ready = DesktopToolOperationAvailability(status: .ready, diagnostic: nil)
        return DesktopDeepLinksCapability(
            list: ready,
            save: ready,
            delete: ready,
            openURL: ready
        )
    }

    func listDeepLinks(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinkCollection {
        try Self.deepLinkCollection(
            try await client.savedDeepLinks(applicationID: target.applicationID),
            expectedApplicationID: target.applicationID
        )
    }

    func observeDeepLinks(
        target: DesktopDeepLinksTarget
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopDeepLinkCollection, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<SavedDeepLinkCollection>.deepLinks(applicationID: target.applicationID)),
            topic: "deepLinks"
        ) { (collection: SavedDeepLinkCollection) -> Result<DesktopDeepLinkCollection, any Error> in
            Result { try Self.deepLinkCollection(collection, expectedApplicationID: target.applicationID) }
        }
    }

    func saveDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL,
        name: String
    ) async throws -> DesktopSavedDeepLink {
        try Self.savedDeepLink(
            try await client.saveDeepLink(
                applicationID: target.applicationID,
                name: name,
                url: url
            ),
            expectedApplicationID: target.applicationID,
            expectedName: name,
            expectedURL: url
        )
    }

    func deleteDeepLink(
        target: DesktopDeepLinksTarget,
        id: String
    ) async throws {
        try Self.validateDeepLinkDeletion(
            try await client.deleteSavedDeepLink(
                applicationID: target.applicationID,
                linkID: id
            ),
            expectedApplicationID: target.applicationID,
            expectedLinkID: id
        )
    }

    func openDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL
    ) async throws {
        _ = try await client.openURL(deviceID: target.deviceID, url: url)
    }

    static func deepLinkCollection(
        _ result: SavedDeepLinkCollection,
        expectedApplicationID: String
    ) throws -> DesktopDeepLinkCollection {
        guard result.applicationID == expectedApplicationID else {
            throw DesktopDeepLinksServiceError.staleTarget(
                "deep_links_collection_application_mismatch"
            )
        }
        var identifiers = Set<String>()
        var previousCreatedAt: Date?
        let links = try result.links.map { link in
            guard link.applicationID == expectedApplicationID else {
                throw DesktopDeepLinksServiceError.staleTarget(
                    "deep_links_item_application_mismatch"
                )
            }
            guard !link.id.isEmpty, identifiers.insert(link.id).inserted else {
                throw DesktopDeepLinksServiceError.invalidResponse(
                    "deep_links_item_identifier_invalid"
                )
            }
            guard !link.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  link.url.scheme?.isEmpty == false
            else {
                throw DesktopDeepLinksServiceError.invalidResponse(
                    "deep_links_item_content_invalid"
                )
            }
            if let previousCreatedAt, link.createdAt > previousCreatedAt {
                throw DesktopDeepLinksServiceError.invalidResponse(
                    "deep_links_collection_order_invalid"
                )
            }
            previousCreatedAt = link.createdAt
            return DesktopSavedDeepLink(
                id: link.id,
                applicationID: link.applicationID,
                name: link.name,
                url: link.url,
                createdAt: link.createdAt
            )
        }
        return DesktopDeepLinkCollection(applicationID: expectedApplicationID, links: links)
    }

    static func savedDeepLink(
        _ result: SavedDeepLinkCollection,
        expectedApplicationID: String,
        expectedName: String,
        expectedURL: URL
    ) throws -> DesktopSavedDeepLink {
        let collection = try deepLinkCollection(
            result,
            expectedApplicationID: expectedApplicationID
        )
        guard let saved = collection.links.first,
              saved.name == expectedName,
              saved.url == expectedURL
        else {
            throw DesktopDeepLinksServiceError.invalidResponse(
                "deep_links_saved_item_missing"
            )
        }
        return saved
    }

    static func validateDeepLinkDeletion(
        _ result: SavedDeepLinkDeletion,
        expectedApplicationID: String,
        expectedLinkID: String
    ) throws {
        guard result.applicationID == expectedApplicationID,
              result.linkID == expectedLinkID
        else {
            throw DesktopDeepLinksServiceError.staleTarget(
                "deep_links_deletion_target_mismatch"
            )
        }
        guard result.deleted else {
            throw DesktopDeepLinksServiceError.invalidResponse(
                "deep_links_deletion_not_confirmed"
            )
        }
    }
}
