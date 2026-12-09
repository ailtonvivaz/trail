import Foundation
import TrailRuntime

/// Exactly what Trail changed in one device's override store, and how to put it back.
///
/// `previousValues` carries only the labels that already had an entry, so reverting restores the
/// runtime's own `<false/>` entries instead of deleting them.
public struct SimulatorOverrideMutation: Codable, Hashable, Sendable {
    public let disabledLabels: [String]
    public let previousValues: [String: Bool]

    public init(disabledLabels: [String], previousValues: [String: Bool]) {
        self.disabledLabels = disabledLabels
        self.previousValues = previousValues
    }

    public var isEmpty: Bool { disabledLabels.isEmpty }
}

/// The per-device file `launchd_sim` reads once, when it starts, to decide which jobs stay unloaded.
///
/// `<key>label</key><true/>` keeps a job from loading. The file lives on the host, outside the
/// device's data directory, and is only meaningful while the device is shut down: a booted
/// `launchd_sim` has already read it, and rewrites it from memory at shutdown — which is exactly
/// what makes Trail's slim boot leave nothing behind.
///
/// Reading back the file Trail just wrote proves nothing. The proof is the runtime's own
/// view, which `SimulatorLaunchdControl` provides.
public struct SimulatorOverrideStore: Sendable {
    public let udid: String
    private let rootDirectory: URL

    public init(
        udid: String,
        rootDirectory: URL = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)
    ) {
        self.udid = udid
        self.rootDirectory = rootDirectory
    }

    private var fileManager: FileManager { .default }

    public var directoryURL: URL {
        rootDirectory.appendingPathComponent(
            "com.apple.CoreSimulator.SimDevice.\(udid)",
            isDirectory: true
        )
    }

    public var fileURL: URL {
        directoryURL.appendingPathComponent("disabled.plist", isDirectory: false)
    }

    public var exists: Bool {
        fileManager.fileExists(atPath: fileURL.path)
    }

    /// The store as it is now. A missing file is an empty store, not an error: a device that has
    /// never booted has no store yet.
    public func read() throws -> [String: Bool] {
        guard fileManager.fileExists(atPath: fileURL.path) else { return [:] }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Could not read the Simulator override store.",
                details: [
                    .init(key: "udid", value: udid),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let entries = plist as? [String: Bool]
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Simulator override store is not a dictionary of booleans.",
                details: [.init(key: "udid", value: udid)]
            )
        }
        return entries
    }

    /// What disabling `labels` would change, without touching the file.
    ///
    /// The plan is written to the journal before the store, so a daemon that dies mid-write has
    /// already recorded more than it did, never less.
    public func plan(disabling labels: some Sequence<String>) throws -> SimulatorOverrideMutation {
        let store = try read()
        var disabled: [String] = []
        var previous: [String: Bool] = [:]

        for label in labels where store[label] != true {
            if let existing = store[label] {
                previous[label] = existing
            }
            disabled.append(label)
        }
        return SimulatorOverrideMutation(
            disabledLabels: disabled.sorted(),
            previousValues: previous
        )
    }

    /// Writes a planned mutation into the store.
    ///
    /// Every entry already in the store is kept: the runtime writes its own `<false/>` entries
    /// there, and dropping them would change the device beyond what Trail asked for.
    public func apply(_ mutation: SimulatorOverrideMutation) throws {
        guard !mutation.isEmpty else { return }
        var store = try read()
        for label in mutation.disabledLabels {
            store[label] = true
        }
        try write(store)
    }

    /// Plans and applies in one step.
    @discardableResult
    public func disable(_ labels: some Sequence<String>) throws -> SimulatorOverrideMutation {
        let mutation = try plan(disabling: labels)
        try apply(mutation)
        return mutation
    }

    /// Puts back exactly what `mutation` changed, and nothing else.
    ///
    /// Idempotent: a mutation already reverted finds its labels gone and writes nothing. Only the
    /// shut-down half of the undo goes through here; a booted device is undone with
    /// `launchctl enable`, because `launchd_sim` would overwrite the file at shutdown anyway.
    @discardableResult
    public func revert(_ mutation: SimulatorOverrideMutation) throws -> Bool {
        guard !mutation.isEmpty, exists else { return false }
        var store = try read()
        var changed = false

        for label in mutation.disabledLabels {
            if let restored = mutation.previousValues[label] {
                if store[label] != restored {
                    store[label] = restored
                    changed = true
                }
            } else if store.removeValue(forKey: label) != nil {
                changed = true
            }
        }

        guard changed else { return false }
        try write(store)
        return true
    }

    /// Atomic swap: `launchd_sim` must never read a half-written store.
    private func write(_ store: [String: Bool]) throws {
        do {
            try fileManager.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try PropertyListSerialization.data(
                fromPropertyList: store,
                format: .xml,
                options: 0
            )
            try data.write(to: fileURL, options: .atomic)
            try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fileURL.path)
        } catch {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Could not write the Simulator override store.",
                details: [
                    .init(key: "udid", value: udid),
                    .init(key: "cause", value: String(describing: error)),
                ]
            )
        }
    }
}
