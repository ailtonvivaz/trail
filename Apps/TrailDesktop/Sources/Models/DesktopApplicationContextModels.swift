import Foundation

enum DesktopApplicationPresence: String, CaseIterable, Hashable, Sendable {
    /// On screen, with or without the focus (beside another app on a split screen).
    case foreground
    case obscured
    case background
    case notRunning
    case unknown

    var localizationKey: LocalizedStringResource {
        switch self {
        case .foreground: "application.presence.foreground"
        case .obscured: "application.presence.obscured"
        case .background: "application.presence.background"
        case .notRunning: "application.presence.not_running"
        case .unknown: "application.presence.unknown"
        }
    }
}

enum DesktopApplicationContextHealth: String, Hashable, Sendable {
    case starting
    case healthy
    case recovering
    case pullOnly
    case stopped
}

struct DesktopApplicationContextRevision: Comparable, Hashable, Sendable {
    let generation: UInt64
    let sequence: UInt64

    static func < (
        lhs: DesktopApplicationContextRevision,
        rhs: DesktopApplicationContextRevision
    ) -> Bool {
        if lhs.generation != rhs.generation {
            return lhs.generation < rhs.generation
        }
        return lhs.sequence < rhs.sequence
    }
}

struct DesktopApplicationPresenceHint: Hashable, Sendable {
    let applicationID: String
    let revision: DesktopApplicationContextRevision
}

struct DesktopApplicationContext: Hashable, Sendable {
    let deviceID: String
    let sessionID: String
    let sessionGeneration: UInt64
    let selectedApplicationID: String?
    let presence: DesktopApplicationPresence
    let observedApplicationID: String?
    let hint: DesktopApplicationPresenceHint?
    let revision: DesktopApplicationContextRevision?
    let health: DesktopApplicationContextHealth
    let lastFailureCode: String?
    /// Every app on screen, the focused one first (more than one on a split screen).
    var visibleApplicationIDs: [String] = []
}

struct DesktopApplicationContextState: Hashable, Sendable {
    private(set) var value: DesktopApplicationContext?

    var presence: DesktopApplicationPresence {
        value?.presence ?? .unknown
    }

    var hintApplicationID: String? {
        value?.hint?.applicationID
    }

    @discardableResult
    mutating func apply(_ next: DesktopApplicationContext) -> Bool {
        if let current = value {
            guard Self.accepts(next, after: current) else { return false }
            guard current != next else { return false }
        }
        value = next
        return true
    }

    mutating func reset() {
        value = nil
    }

    private static func accepts(
        _ next: DesktopApplicationContext,
        after current: DesktopApplicationContext
    ) -> Bool {
        guard next.deviceID == current.deviceID else { return false }
        if next.sessionGeneration != current.sessionGeneration {
            return next.sessionGeneration > current.sessionGeneration
        }
        guard next.sessionID == current.sessionID else { return false }

        switch (next.revision, current.revision) {
        case let (nextRevision?, currentRevision?):
            // Selection and health updates are ordered by the follow stream but may retain the
            // same platform-observation revision. Only an older observation is stale.
            return nextRevision >= currentRevision
        case (nil, nil):
            return true
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        }
    }
}

struct DesktopApplicationIcon: Hashable, Sendable {
    static let maximumPayloadBytes = 4 * 1_024 * 1_024

    let data: Data
    let mediaType: String
    let revision: String

    init?(data: Data, mediaType: String, revision: String) {
        guard !data.isEmpty,
              data.count <= Self.maximumPayloadBytes,
              !revision.isEmpty,
              ["image/png", "image/jpeg", "image/webp"].contains(mediaType)
        else {
            return nil
        }
        self.data = data
        self.mediaType = mediaType
        self.revision = revision
    }
}

enum DesktopApplicationIconUnavailableReason: String, Hashable, Sendable {
    case applicationNotInstalled
    case iconNotDeclared
    case iconAssetMissing
    case iconAssetUnreadable
    case invalidImage
    case unsupportedMediaType
    case payloadTooLarge
    case providerUnavailable
}

enum DesktopApplicationIconLoadResult: Hashable, Sendable {
    case available(DesktopApplicationIcon)
    case unchanged(revision: String)
    case unavailable(DesktopApplicationIconUnavailableReason)
}

enum DesktopApplicationIconServiceError: Error, Hashable, Sendable {
    case invalidPayload

    var technicalCode: String { "application_icon_invalid_payload" }
}

struct DesktopApplicationIconRequest: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
    let revisionHint: String?
}
