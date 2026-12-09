import Foundation
import Testing
@testable import TrailDesktop

@Suite("Application context presentation")
struct ApplicationContextPresentationTests {
    @Test("Presence changes do not replace the selected application identity")
    func presenceChangesPreserveSelection() {
        var state = DesktopApplicationContextState()
        let foreground = Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 7,
            sequence: 10
        )
        let background = Self.context(
            selectedApplicationID: "app.fixture",
            presence: .background,
            generation: 7,
            sequence: 11
        )

        let acceptedForeground = state.apply(foreground)
        let acceptedBackground = state.apply(background)
        #expect(acceptedForeground)
        #expect(acceptedBackground)
        #expect(state.value?.selectedApplicationID == "app.fixture")
        #expect(state.presence == .background)
    }

    @Test("Late observations cannot regress presence")
    func rejectsLateObservation() {
        var state = DesktopApplicationContextState()

        let acceptedCurrent = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 4,
            sequence: 9
        ))
        let acceptedLate = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .obscured,
            generation: 4,
            sequence: 8
        ))
        #expect(acceptedCurrent)
        #expect(!acceptedLate)
        #expect(state.presence == .foreground)
    }

    @Test("The same observation revision accepts ordered health and selection updates")
    func equalRevisionAcceptsDerivedStateUpdates() {
        var state = DesktopApplicationContextState()
        let acceptedHealthy = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 4,
            sequence: 9,
            health: .healthy
        ))
        let acceptedStopped = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 4,
            sequence: 9,
            health: .stopped
        ))
        let acceptedSelection = state.apply(Self.context(
            selectedApplicationID: "app.other",
            presence: .background,
            generation: 4,
            sequence: 9,
            health: .stopped
        ))
        #expect(acceptedHealthy)
        #expect(acceptedStopped)
        #expect(acceptedSelection)
        #expect(state.value?.health == .stopped)
        #expect(state.value?.selectedApplicationID == "app.other")
        #expect(state.presence == .background)
    }

    @Test("A new session generation supersedes the prior observation")
    func acceptsNewSessionGeneration() {
        var state = DesktopApplicationContextState()

        let acceptedPrevious = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 4,
            sequence: 90
        ))
        let acceptedNew = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .unknown,
            generation: 5,
            sequence: 1
        ))
        #expect(acceptedPrevious)
        #expect(acceptedNew)
        #expect(state.presence == .unknown)
    }

    @Test("A different session cannot replace the current session at the same generation")
    func rejectsConflictingSessionAtSameGeneration() {
        var state = DesktopApplicationContextState()

        let acceptedCurrent = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .foreground,
            generation: 4,
            sequence: 9,
            sessionID: "session-current"
        ))
        let acceptedConflicting = state.apply(Self.context(
            selectedApplicationID: "app.fixture",
            presence: .background,
            generation: 4,
            sequence: 10,
            sessionID: "session-stale"
        ))
        #expect(acceptedCurrent)
        #expect(!acceptedConflicting)
        #expect(state.presence == .foreground)
    }

    @Test("The application picker excludes system applications without platform branching")
    func pickerFiltersSystemApplications() {
        let inventory = DesktopApplicationInventory(
            applications: [
                DesktopApplication(id: "system.settings", name: "Settings", isSystem: true, bundlePath: nil),
                DesktopApplication(id: "app.fixture", name: "Fixture", isSystem: false, bundlePath: nil),
            ],
            selectedApplicationID: "system.settings"
        )

        #expect(inventory.pickerApplications.map(\.id) == ["app.fixture"])
        #expect(inventory.selectedApplicationID == "system.settings")
    }

    private static func context(
        selectedApplicationID: String?,
        presence: DesktopApplicationPresence,
        generation: UInt64,
        sequence: UInt64,
        sessionID: String? = nil,
        health: DesktopApplicationContextHealth = .healthy
    ) -> DesktopApplicationContext {
        DesktopApplicationContext(
            deviceID: "ios:first",
            sessionID: sessionID ?? "session-\(generation)",
            sessionGeneration: generation,
            selectedApplicationID: selectedApplicationID,
            presence: presence,
            observedApplicationID: selectedApplicationID,
            hint: nil,
            revision: DesktopApplicationContextRevision(
                generation: generation,
                sequence: sequence
            ),
            health: health,
            lastFailureCode: nil
        )
    }
}

@Suite("Application icon cache")
struct ApplicationIconCacheTests {
    @Test("Concurrent requests share one icon load")
    func deduplicatesConcurrentLoads() async throws {
        let cache = ApplicationIconCache()
        let probe = IconLoaderProbe(icon: Self.icon(revision: "v1"))

        let first = Task {
            try await cache.icon(
                deviceID: "ios:first",
                applicationID: "app.fixture",
                load: probe.load
            )
        }
        await probe.waitUntilCalled()
        let second = Task {
            try await cache.icon(
                deviceID: "ios:first",
                applicationID: "app.fixture",
                load: probe.load
            )
        }
        await Task.yield()

        #expect(await probe.callCount == 1)
        await probe.resume()
        #expect(try await first.value == Self.icon(revision: "v1"))
        #expect(try await second.value == Self.icon(revision: "v1"))
        #expect(await cache.cachedEntryCount() == 1)
    }

    @Test("A changed revision invalidates the cached icon")
    func revisionChangeReloadsIcon() async throws {
        let cache = ApplicationIconCache()
        let counter = IconLoadCounter()

        let first = try await cache.icon(
            deviceID: "android:first",
            applicationID: "app.fixture"
        ) { request in
            await counter.record()
            #expect(request.revisionHint == nil)
            return .available(Self.icon(revision: "v1"))
        }
        let second = try await cache.icon(
            deviceID: "android:first",
            applicationID: "app.fixture"
        ) { request in
            await counter.record()
            #expect(request.revisionHint == "v1")
            return .available(Self.icon(revision: "v2"))
        }
        #expect(first == Self.icon(revision: "v1"))
        #expect(second == Self.icon(revision: "v2"))
        #expect(await counter.count == 2)
    }

    @Test("A descriptor-only unchanged response preserves the cached icon")
    func unchangedRevisionReusesCachedIcon() async throws {
        let cache = ApplicationIconCache()
        let icon = Self.icon(revision: "v1")

        _ = try await cache.icon(
            deviceID: "ios:first",
            applicationID: "app.fixture"
        ) { _ in .available(icon) }
        let reused = try await cache.icon(
            deviceID: "ios:first",
            applicationID: "app.fixture"
        ) { request in
            #expect(request.revisionHint == "v1")
            return .unchanged(revision: "v1")
        }

        #expect(reused == icon)
        #expect(await cache.cachedEntryCount() == 1)
    }

    @Test("An authoritative unavailable descriptor invalidates cached bytes")
    func unavailableDescriptorInvalidatesIcon() async throws {
        let cache = ApplicationIconCache()

        _ = try await cache.icon(
            deviceID: "ios:first",
            applicationID: "app.fixture"
        ) { _ in .available(Self.icon(revision: "v1")) }
        let unavailable = try await cache.icon(
            deviceID: "ios:first",
            applicationID: "app.fixture"
        ) { request in
            #expect(request.revisionHint == "v1")
            return .unavailable(.iconAssetMissing)
        }

        #expect(unavailable == nil)
        #expect(await cache.cachedEntryCount() == 0)
    }

    @Test("Explicit invalidation prevents an old load from entering the cache")
    func invalidationFencesInFlightLoad() async throws {
        let cache = ApplicationIconCache()
        let probe = IconLoaderProbe(icon: Self.icon(revision: "v1"))

        let load = Task {
            try await cache.icon(
                deviceID: "ios:first",
                applicationID: "app.fixture",
                load: probe.load
            )
        }
        await probe.waitUntilCalled()
        await cache.invalidate(deviceID: "ios:first", applicationID: "app.fixture")
        await probe.resume()

        #expect(try await load.value == nil)
        #expect(await cache.cachedEntryCount() == 0)
    }

    private static func icon(revision: String) -> DesktopApplicationIcon {
        DesktopApplicationIcon(
            data: Data([0x89, 0x50, 0x4e, 0x47]),
            mediaType: "image/png",
            revision: revision
        )!
    }
}

private actor IconLoadCounter {
    private(set) var count = 0

    func record() {
        count += 1
    }
}

private actor IconLoaderProbe {
    private let icon: DesktopApplicationIcon
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var resumed = false
    private(set) var callCount = 0

    init(icon: DesktopApplicationIcon) {
        self.icon = icon
    }

    func load(
        _ request: DesktopApplicationIconRequest
    ) async throws -> DesktopApplicationIconLoadResult {
        _ = request
        callCount += 1
        for waiter in waiters {
            waiter.resume()
        }
        waiters.removeAll(keepingCapacity: true)
        if !resumed {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
            }
        }
        return .available(icon)
    }

    func waitUntilCalled() async {
        if callCount > 0 { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func resume() {
        resumed = true
        continuation?.resume()
        continuation = nil
    }
}
