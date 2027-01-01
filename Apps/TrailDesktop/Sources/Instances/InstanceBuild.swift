import Foundation
import Observation
import TrailClient
import TrailLogging

enum InstanceBuild {
    static func accepts(_ file: URL) -> Bool {
        file.isFileURL && ["app", "apk"].contains(file.pathExtension)
    }

    static func name(of file: URL) -> String {
        file.deletingPathExtension().lastPathComponent
    }
}

/// Only the Desktop that supplied a file can open another copy of it. A bundle ID alone
/// cannot tell two builds apart. Discarding an instance also forgets its source.
@MainActor @Observable
final class InstanceBuildLibrary {
    private static let sourceKey = "instances.localBuilds"
    private var sources: [String: String]
    private var names: [String: String] = [:]
    private(set) var versions: [String: String] = [:]
    private var artwork: [String: DesktopApplicationIcon] = [:]
    @ObservationIgnored private var requests: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var loaded: Set<String> = []
    @ObservationIgnored private var published: Set<String> = []
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        sources = defaults.dictionary(forKey: Self.sourceKey) as? [String: String] ?? [:]
        published = Set(sources.keys)
    }

    func file(for card: InstanceCard) -> URL? {
        if let file = card.file { return file }
        guard let id = card.deviceID, let path = sources[id] else { return nil }
        return URL(fileURLWithPath: path)
    }

    func name(for card: InstanceCard) -> String {
        if let id = card.deviceID, let name = names[id] { return name }
        if let file = file(for: card) { return InstanceBuild.name(of: file) }
        return card.applicationID ?? ""
    }

    func title(for card: InstanceCard) -> String {
        let name = name(for: card)
        guard let ordinal = card.ordinal else { return name }
        return "\(name) \(ordinal.formatted())"
    }

    func icon(for card: InstanceCard) -> DesktopApplicationIcon? {
        card.deviceID.flatMap { artwork[$0] }
    }

    func remember(file: URL, instance: AppInstance) {
        sources[instance.id] = file.standardizedFileURL.path
        defaults.set(sources, forKey: Self.sourceKey)
    }

    /// App metadata is immutable for the lifetime of this target. Fetch it once when
    /// the topic publishes the ID, even for instances launched from another client.
    func follow(_ instances: [AppInstance], service: any DesktopServicing, captures: CaptureLibrary) {
        let current = Set(instances.map(\.id))
        // A reply may lead its publication. A snapshot is definitive for a previously
        // published ID, never for one that is still awaiting its first push.
        let expired = published.subtracting(current)
        for id in expired {
            requests.removeValue(forKey: id)?.cancel()
            loaded.remove(id)
            names.removeValue(forKey: id)
            versions.removeValue(forKey: id)
            artwork.removeValue(forKey: id)
            sources.removeValue(forKey: id)
        }
        if !expired.isEmpty { defaults.set(sources, forKey: Self.sourceKey) }
        published = current

        for instance in instances where instance.state == .ready {
            let id = instance.id
            guard !loaded.contains(id), requests[id] == nil else { continue }
            if !instance.operations.contains("list_apps") {
                if let name = captures.knownApplicationName(instance.applicationID) { names[id] = name }
                continue
            }
            requests[id] = Task { [weak self] in
                defer { self?.requests[id] = nil }
                do {
                    let inventory = try await service.applications(deviceID: id)
                    try Task.checkCancellation()
                    guard let self, published.contains(id),
                          let app = inventory.applications.first(where: { $0.id == instance.applicationID })
                    else { return }
                    versions[id] = app.versionAndBuild
                    if app.name != app.id {
                        names[id] = app.name
                        captures.rememberApplications([app])
                    }
                    if instance.operations.contains("get_app.icon"),
                       case let .available(icon) = try await service.applicationIcon(
                           deviceID: id, applicationID: app.id, revisionHint: nil
                       ) {
                        try Task.checkCancellation()
                        artwork[id] = icon
                        captures.rememberIcon(icon, for: app.id)
                    }
                    loaded.insert(id)
                } catch is CancellationError {
                    DesktopLog.runtime.debug("Instance presentation request cancelled")
                } catch {
                    DesktopLog.runtime.debug("Instance presentation unavailable code=\(error: error)")
                }
            }
        }
    }

    func stop() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
    }
}
