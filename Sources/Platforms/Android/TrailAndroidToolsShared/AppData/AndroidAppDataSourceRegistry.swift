import Foundation
import TrailRuntime
import TrailTools

struct AndroidAppDataSourceScope: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let generation: UInt64
    let bootIdentity: String
    let applicationID: String

    init(context: ToolSessionContext, applicationID: String) {
        deviceID = context.deviceID.rawValue
        sessionID = context.sessionID
        generation = context.generation
        bootIdentity = context.access.bootIdentity.lowercased()
        self.applicationID = applicationID
    }
}

actor AndroidAppDataSourceRegistry {
    static let shared = AndroidAppDataSourceRegistry()

    struct Reference: Hashable, Sendable {
        let kind: AppDataSourceKind
        let relativePath: String
    }

    private struct Entry: Sendable {
        let tokenByReference: [Reference: String]
        let referenceByToken: [String: Reference]
        let lastAccess: UInt64
    }

    private static let maximumScopes = 128
    private static let tokenPrefix = "android-app-data-"

    private var entries: [AndroidAppDataSourceScope: Entry] = [:]
    private var accessClock: UInt64 = 0

    func publish(
        _ payload: AppDataSourceListPayload,
        for scope: AndroidAppDataSourceScope,
    ) throws -> AppDataSourceListPayload {
        let previous = entries[scope]
        var tokenByReference: [Reference: String] = [:]
        var referenceByToken: [String: Reference] = [:]
        var reservedTokens = Set<String>()
        if let previous {
            reservedTokens.formUnion(previous.referenceByToken.keys)
        }
        var published: [AppDataSource] = []
        published.reserveCapacity(payload.sources.count)

        for source in payload.sources {
            try AndroidAppDataSourceToken.validate(source.sourceID)
            _ = try AndroidAppDataSourceReference.parse(source.sourceID)
            let reference = Reference(kind: source.kind, relativePath: source.sourceID)
            let token = previous?.tokenByReference[reference]
                ?? makeToken(excluding: reservedTokens)
            reservedTokens.insert(token)
            tokenByReference[reference] = token
            referenceByToken[token] = reference
            published.append(AppDataSource(
                kind: source.kind,
                name: source.name,
                sourceID: token,
            ))
        }

        entries[scope] = Entry(
            tokenByReference: tokenByReference,
            referenceByToken: referenceByToken,
            lastAccess: nextAccess(),
        )
        evictLeastRecentlyUsedScopesIfNeeded()
        return AppDataSourceListPayload(
            sources: published,
            note: payload.note,
            truncated: payload.truncated,
        )
    }

    func resolve(
        _ sourceID: String,
        for scope: AndroidAppDataSourceScope,
    ) throws -> Reference {
        guard var entry = entries[scope],
              let reference = entry.referenceByToken[sourceID]
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android App Data source token was not issued for this Session.",
                details: [
                    .init(key: "field", value: "sourceId"),
                    .init(key: "reason", value: "provider_token"),
                ],
            )
        }
        entry = Entry(
            tokenByReference: entry.tokenByReference,
            referenceByToken: entry.referenceByToken,
            lastAccess: nextAccess(),
        )
        entries[scope] = entry
        return reference
    }

    private func makeToken(excluding existingTokens: Set<String>) -> String {
        while true {
            let token = Self.tokenPrefix + UUID().uuidString.lowercased()
            if !existingTokens.contains(token) { return token }
        }
    }

    private func nextAccess() -> UInt64 {
        accessClock &+= 1
        return accessClock
    }

    private func evictLeastRecentlyUsedScopesIfNeeded() {
        while entries.count > Self.maximumScopes,
              let leastRecentlyUsed = entries.min(by: {
                  $0.value.lastAccess < $1.value.lastAccess
              })?.key
        {
            entries.removeValue(forKey: leastRecentlyUsed)
        }
    }
}
