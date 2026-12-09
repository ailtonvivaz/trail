import Foundation
import TrailLogging
import TrailRuntime

/// Reads and changes the physical device preferences, and pushes them to the runtime: the
/// `WirelessOnPlugPolicy` the iOS and Android adapters share. One place for the CLI, the Desktop and
/// the `physicalDevicePreferences` topic.
actor PhysicalDevicePreferencesController {
    private let store: any PhysicalDevicePreferencesStoring
    private static let logger = TrailLogger(.daemon, "physical-device-preferences")
    private let wirelessOnPlug: WirelessOnPlugPolicy
    private let localNetwork: LocalNetworkIntent
    private var intentPersistence: Task<Void, Never>?
    private var preferences = PhysicalDevicePreferences()
    private var loaded = false
    private var subscribers: [UUID: AsyncStream<PhysicalDevicePreferences>.Continuation] = [:]

    init(
        store: any PhysicalDevicePreferencesStoring,
        wirelessOnPlug: WirelessOnPlugPolicy,
        localNetwork: LocalNetworkIntent = LocalNetworkIntent()
    ) {
        self.store = store
        self.wirelessOnPlug = wirelessOnPlug
        self.localNetwork = localNetwork
    }

    /// Reads the file once and applies it to the policy; later calls return the value in memory.
    @discardableResult
    func load() async -> PhysicalDevicePreferences {
        if !loaded {
            preferences = await store.load()
            loaded = true
            wirelessOnPlug.set(preferences.turnOnWirelessWhenPlugged)
            // Listen before restoring, so a gesture right after startup is never lost.
            let intentChanges = localNetwork.changes()
            intentPersistence = Task { [weak self] in
                for await granted in intentChanges where granted { await self?.persistLocalNetworkIntent() }
            }
            localNetwork.restore(preferences.localNetworkIntent)
        }
        return preferences
    }

    func current() async -> PhysicalDevicePreferences { await load() }

    /// Saves first, then applies: a write that fails changes nothing.
    @discardableResult
    func set(turnOnWirelessWhenPlugged: Bool) async throws -> PhysicalDevicePreferences {
        await load()
        var updated = preferences
        updated.turnOnWirelessWhenPlugged = turnOnWirelessWhenPlugged
        guard updated != preferences else { return preferences }
        try await store.save(updated)
        preferences = updated
        wirelessOnPlug.set(updated.turnOnWirelessWhenPlugged)
        // Turning Wi-Fi on for plugged devices is itself the Wi-Fi gesture.
        if updated.turnOnWirelessWhenPlugged { localNetwork.grant() }
        for continuation in subscribers.values { continuation.yield(updated) }
        return updated
    }

    /// The current preferences at once, then each change.
    func changes() async -> AsyncStream<PhysicalDevicePreferences> {
        let first = await load()
        let (stream, continuation) = AsyncStream<PhysicalDevicePreferences>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in await self?.removeSubscriber(id) }
        }
        continuation.yield(first)
        return stream
    }

    /// A gesture granted Local Network: remembers it so the next start browses without a new gesture.
    private func persistLocalNetworkIntent() async {
        guard !preferences.localNetworkIntent else { return }
        var updated = preferences
        updated.localNetworkIntent = true
        do {
            try await store.save(updated)
            // The actor is re-entrant at the save: set only this field on the value as it is now, never the copy.
            preferences.localNetworkIntent = true
        } catch {
            Self.logger.debug("Local Network intent could not be saved", ["error": .error(error)])
        }
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }
}
