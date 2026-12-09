import Foundation

actor ApplicationIconCache {
    typealias Loader = @Sendable (
        DesktopApplicationIconRequest
    ) async throws -> DesktopApplicationIconLoadResult

    private struct Identity: Hashable, Sendable {
        let deviceID: String
        let applicationID: String
    }

    private struct Entry: Sendable {
        let icon: DesktopApplicationIcon
        var lastAccess: UInt64
    }

    private struct InFlight: Sendable {
        let epoch: UInt64
        let task: Task<Resolution, any Error>
    }

    private enum Resolution: Sendable {
        case icon(DesktopApplicationIcon)
        case unavailable
    }

    private let capacity: Int
    private var entries: [Identity: Entry] = [:]
    private var inFlight: [DesktopApplicationIconRequest: InFlight] = [:]
    private var epochs: [Identity: UInt64] = [:]
    private var accessSequence: UInt64 = 0

    init(capacity: Int = 128) {
        precondition(capacity > 0, "Application icon cache capacity must be positive")
        self.capacity = capacity
    }

    func icon(
        deviceID: String,
        applicationID: String,
        load: @escaping Loader
    ) async throws -> DesktopApplicationIcon? {
        let identity = Identity(deviceID: deviceID, applicationID: applicationID)
        let cachedIcon = entries[identity]?.icon
        let request = DesktopApplicationIconRequest(
            deviceID: deviceID,
            applicationID: applicationID,
            revisionHint: cachedIcon?.revision
        )

        if let existing = inFlight[request] {
            let resolution = try await existing.task.value
            guard epochs[identity, default: 0] == existing.epoch else { return nil }
            if inFlight[request]?.epoch == existing.epoch {
                return Self.icon(from: resolution)
            }
            guard var entry = entries[identity] else { return nil }
            accessSequence &+= 1
            entry.lastAccess = accessSequence
            entries[identity] = entry
            return entry.icon
        }

        let epoch = epochs[identity, default: 0]
        let task = Task {
            switch try await load(request) {
            case let .available(icon):
                return Resolution.icon(icon)
            case let .unchanged(revision):
                guard let cachedIcon, cachedIcon.revision == revision else {
                    throw ApplicationIconCacheError.unmatchedUnchangedRevision
                }
                return Resolution.icon(cachedIcon)
            case .unavailable:
                return Resolution.unavailable
            }
        }
        inFlight[request] = InFlight(epoch: epoch, task: task)

        do {
            let resolution = try await task.value
            guard inFlight[request]?.epoch == epoch else { return nil }
            inFlight[request] = nil
            guard epochs[identity, default: 0] == epoch else { return nil }

            switch resolution {
            case let .icon(icon):
                accessSequence &+= 1
                entries[identity] = Entry(icon: icon, lastAccess: accessSequence)
                evictIfNeeded()
                return icon
            case .unavailable:
                entries[identity] = nil
                return nil
            }
        } catch {
            if inFlight[request]?.epoch == epoch {
                inFlight[request] = nil
            }
            throw error
        }
    }

    func invalidate(deviceID: String, applicationID: String? = nil) {
        let identities = Set(entries.keys.filter {
            $0.deviceID == deviceID && (applicationID == nil || $0.applicationID == applicationID)
        }).union(inFlight.keys.compactMap { request in
            guard request.deviceID == deviceID,
                  applicationID == nil || request.applicationID == applicationID
            else {
                return nil
            }
            return Identity(deviceID: request.deviceID, applicationID: request.applicationID)
        })

        for identity in identities {
            invalidate(identity)
        }
    }

    func removeAll() {
        for flight in inFlight.values {
            flight.task.cancel()
        }
        entries.removeAll(keepingCapacity: true)
        inFlight.removeAll(keepingCapacity: true)
        epochs.removeAll(keepingCapacity: true)
    }

    func cachedEntryCount() -> Int {
        entries.count
    }

    private static func icon(from resolution: Resolution) -> DesktopApplicationIcon? {
        switch resolution {
        case let .icon(icon):
            icon
        case .unavailable:
            nil
        }
    }

    private func invalidate(_ identity: Identity) {
        epochs[identity, default: 0] &+= 1
        entries[identity] = nil
        let requests = inFlight.keys.filter {
            $0.deviceID == identity.deviceID && $0.applicationID == identity.applicationID
        }
        for request in requests {
            inFlight.removeValue(forKey: request)?.task.cancel()
        }
    }

    private func evictIfNeeded() {
        while entries.count > capacity,
              let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key
        {
            entries[oldest] = nil
        }
    }
}

enum ApplicationIconCacheError: Error, Hashable, Sendable {
    case unmatchedUnchangedRevision
}
