import Foundation
import Synchronization
import TrailRuntime

/// One launchd job of a Simulator runtime.
///
/// `plistPath` is the path `launchctl bootstrap` takes, and it is the **host** path inside the
/// mounted RuntimeRoot — the same path `launchctl print` reports for a loaded job. A guest-looking
/// `/System/Library/LaunchDaemons/…` is not an error there: a Simulator process reads the host
/// filesystem, so macOS's own job of that name would be bootstrapped into the guest instead.
public struct RuntimeLaunchdJob: Hashable, Sendable {
    public let label: String
    public let plistPath: String
    public let directory: String

    public init(label: String, plistPath: String, directory: String) {
        self.label = label
        self.plistPath = plistPath
        self.directory = directory
    }

    var fileName: String { (plistPath as NSString).lastPathComponent }
}

/// Every launchd job a runtime build ships, read from its RuntimeRoot.
///
/// The label is read from each plist's `Label` key, never guessed from the file name: ten jobs of
/// iOS 27.2 are named one way and labeled another (`com.apple.nanoprefsyncd.plist` is
/// `com.apple.nanoprefsyncd.2`). A catalog label with no job here cannot be disabled — and could
/// not be brought back either — so it is dropped from the profile and reported.
public struct RuntimeLaunchdInventory: Hashable, Sendable {
    public let runtimeBuild: String
    public let jobsByLabel: [String: RuntimeLaunchdJob]

    public init(runtimeBuild: String, jobsByLabel: [String: RuntimeLaunchdJob]) {
        self.runtimeBuild = runtimeBuild
        self.jobsByLabel = jobsByLabel
    }

    public var labels: Set<String> { Set(jobsByLabel.keys) }

    public func job(for label: String) -> RuntimeLaunchdJob? { jobsByLabel[label] }

    /// Plist paths for `labels`, in the order given, skipping what this runtime lacks.
    public func plistPaths(for labels: some Sequence<String>) -> [String] {
        labels.compactMap { jobsByLabel[$0]?.plistPath }
    }

    /// Jobs for `labels`, sorted by label, skipping what this runtime lacks.
    public func jobs(for labels: some Sequence<String>) -> [RuntimeLaunchdJob] {
        labels.compactMap { jobsByLabel[$0] }.sorted { $0.label < $1.label }
    }

    /// The three directories `launchd_sim` bootstraps from.
    static let jobDirectories = ["LaunchDaemons", "LaunchAgents", "LaunchAngels"]

    /// Reads the inventory of the runtime mounted at `runtimeRoot`.
    ///
    /// An unreadable plist is skipped with a debug line: a single malformed job must not cost the
    /// whole inventory, and the label it would have carried shows up as `missingInRuntime`.
    public static func scan(
        runtimeRoot: URL,
        runtimeBuild: String,
        fileManager: FileManager = .default
    ) throws -> RuntimeLaunchdInventory {
        var jobs: [String: RuntimeLaunchdJob] = [:]
        var scannedDirectories = 0

        for directory in jobDirectories {
            let hostDirectory = runtimeRoot
                .appendingPathComponent("System", isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent(directory, isDirectory: true)
            guard let names = try? fileManager.contentsOfDirectory(atPath: hostDirectory.path) else {
                IOSSimulatorLog.runtime.debug(
                    "Simulator runtime has no \(directory, privacy: .private) directory at \(runtimeRoot.path, privacy: .private)"
                )
                continue
            }
            scannedDirectories += 1

            for name in names.sorted() where name.hasSuffix(".plist") {
                let hostURL = hostDirectory.appendingPathComponent(name)
                guard let label = label(ofPlistAt: hostURL) else { continue }
                let job = RuntimeLaunchdJob(
                    label: label,
                    plistPath: hostURL.path,
                    directory: directory
                )
                // Two files can carry one label (`systemstatusd` and `systemstatusd-nonui`). The
                // file named after the label wins, so the choice does not depend on scan order.
                if let existing = jobs[label], existing.fileName == "\(label).plist" {
                    continue
                }
                jobs[label] = job
            }
        }

        guard scannedDirectories > 0 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator runtime has no launchd job directories.",
                details: [
                    .init(key: "runtimeRoot", value: runtimeRoot.path),
                    .init(key: "runtimeBuild", value: runtimeBuild),
                ]
            )
        }

        return RuntimeLaunchdInventory(runtimeBuild: runtimeBuild, jobsByLabel: jobs)
    }

    private static func label(ofPlistAt url: URL) -> String? {
        do {
            let data = try Data(contentsOf: url)
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            guard let dictionary = plist as? [String: Any],
                  let label = dictionary["Label"] as? String,
                  !label.isEmpty
            else {
                return nil
            }
            return label
        } catch {
            IOSSimulatorLog.runtime.debug(
                "Skipping unreadable launchd plist \(url.lastPathComponent, privacy: .private); cause=\(error: error)"
            )
            return nil
        }
    }
}

/// Keeps one inventory per runtime build for the life of the process.
///
/// Scanning reads ~360 plists; the result only changes when the installed runtime does, and a new
/// runtime always arrives with a new build string.
public final class RuntimeLaunchdInventoryCache: Sendable {
    private let inventories = Mutex<[String: RuntimeLaunchdInventory]>([:])

    public init() {}

    public func inventory(
        runtimeBuild: String,
        runtimeRoot: URL
    ) throws -> RuntimeLaunchdInventory {
        if let cached = inventories.withLock({ $0[runtimeBuild] }) {
            return cached
        }
        let scanned = try RuntimeLaunchdInventory.scan(
            runtimeRoot: runtimeRoot,
            runtimeBuild: runtimeBuild
        )
        inventories.withLock { $0[runtimeBuild] = scanned }
        return scanned
    }
}

/// A runtime as `simctl list runtimes` reports it.
public struct SimulatorRuntimeDescriptor: Hashable, Sendable {
    public let identifier: String
    public let build: String
    public let version: String
    public let rootURL: URL

    public init(identifier: String, build: String, version: String, rootURL: URL) {
        self.identifier = identifier
        self.build = build
        self.version = version
        self.rootURL = rootURL
    }
}

/// Parses `xcrun simctl list runtimes --json`.
///
/// The runtime root is a cryptex mount path that changes with every runtime update, so it is read
/// from simctl rather than composed from the identifier.
public struct SimulatorRuntimeCatalogParser: Sendable {
    public init() {}

    public func parse(_ data: Data) throws -> [SimulatorRuntimeDescriptor] {
        let document: Document
        do {
            document = try JSONDecoder().decode(Document.self, from: data)
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not decode the iOS Simulator runtime list.",
                retryable: true,
                details: [.init(key: "source", value: "xcrun simctl list runtimes --json")]
            )
        }
        return document.runtimes.compactMap { runtime in
            guard runtime.isAvailable ?? true,
                  let identifier = runtime.identifier,
                  let build = runtime.buildversion,
                  let root = runtime.runtimeRoot,
                  !root.isEmpty
            else {
                return nil
            }
            return SimulatorRuntimeDescriptor(
                identifier: identifier,
                build: build,
                version: runtime.version ?? "",
                rootURL: URL(fileURLWithPath: root, isDirectory: true)
            )
        }
    }

    private struct Document: Decodable {
        let runtimes: [Runtime]
    }

    private struct Runtime: Decodable {
        let identifier: String?
        let buildversion: String?
        let version: String?
        let runtimeRoot: String?
        let isAvailable: Bool?
    }
}
