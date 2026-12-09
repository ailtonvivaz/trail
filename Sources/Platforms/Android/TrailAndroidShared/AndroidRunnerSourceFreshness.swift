import Foundation

/// Whether a development Runner APK was built from the Runner sources as they are now.
///
/// The daemon never runs Gradle, so a Kotlin change without `packageRunnerArtifact` would ship
/// the stale APK under the stale identity, and the device would keep the old Runner. The APK's
/// `artifactGeneration` is `sha256-<fingerprint>` of the Gradle inputs
/// (`android/app/build.gradle.kts`, `runnerInputFingerprint`), so the answer is the same
/// fingerprint recomputed here: equal = fresh, different = stale.
///
/// A modification time newer than the manifest only says it is worth hashing. It is never the
/// verdict: a checkout or `touch` that leaves the content as it was makes Gradle skip the task
/// (up to date), so a stale verdict from times alone could never be cleared (measured).
package enum AndroidRunnerSourceFreshness {
    static let remediation = "cd android && ./gradlew :app:packageRunnerArtifact"

    /// Relative to the Gradle project root, mirroring `runnerFingerprintInputs`.
    static let buildInputFiles = [
        "app/build.gradle.kts",
        "build.gradle.kts",
        "settings.gradle.kts",
        "gradle.properties",
        "gradle/wrapper/gradle-wrapper.properties",
    ]
    static let sourceTree = "app/src"

    struct StaleInput: Equatable {
        /// Relative to the project root; safe to report (no user path).
        let relativePath: String
    }

    /// An input newer than `builtAt` whose content no longer matches `artifactGeneration`; `nil`
    /// when the artifact describes the sources. A project that cannot be read is not reported
    /// stale: the identity checks at install and handshake still hold, and the failure is logged.
    static func staleInput(
        in project: URL,
        builtAt: Date,
        artifactGeneration: String,
        fileManager: FileManager = .default
    ) -> StaleInput? {
        let inputs = inputFiles(in: project, fileManager: fileManager)
        guard let newer = inputs.first(where: { (modified($0.url) ?? .distantPast) > builtAt }) else {
            return nil
        }
        guard let fingerprint = fingerprint(of: inputs) else { return nil }
        guard "sha256-\(fingerprint)" != artifactGeneration else {
            debugLog("android_runner_freshness_times_only path=\(newer.relativePath)")
            return nil
        }
        return StaleInput(relativePath: newer.relativePath)
    }

    struct Input {
        let relativePath: String
        let url: URL
    }

    /// Every input file, sorted by relative path the way Gradle's fingerprint sorts them.
    /// Hidden files are skipped like Gradle's default excludes (`.DS_Store`, `._*`).
    static func inputFiles(in project: URL, fileManager: FileManager = .default) -> [Input] {
        var inputs = buildInputFiles.compactMap { relative -> Input? in
            let url = project.appendingPathComponent(relative)
            return isRegularFile(url) ? Input(relativePath: relative, url: url) : nil
        }
        let tree = project.appendingPathComponent(sourceTree, isDirectory: true).standardizedFileURL
        if let enumerator = fileManager.enumerator(
            at: tree,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let file as URL in enumerator where isRegularFile(file) {
                let relative = sourceTree + "/" + String(file.standardizedFileURL.path.dropFirst(tree.path.count + 1))
                inputs.append(Input(relativePath: relative, url: file))
            }
        } else {
            debugLog("android_runner_freshness_tree_unreadable")
        }
        return inputs.sorted { $0.relativePath < $1.relativePath }
    }

    /// The Gradle fingerprint: for each file, its path length (Int32, big endian), its path, its
    /// size (Int64, big endian) and its bytes, hashed with SHA-256.
    static func fingerprint(of inputs: [Input]) -> String? {
        var stream = Data()
        for input in inputs {
            let contents: Data
            do {
                contents = try Data(contentsOf: input.url)
            } catch {
                debugLog("android_runner_freshness_input_unreadable path=\(input.relativePath)")
                return nil
            }
            let path = Data(input.relativePath.utf8)
            withUnsafeBytes(of: Int32(path.count).bigEndian) { stream.append(contentsOf: $0) }
            stream.append(path)
            withUnsafeBytes(of: Int64(contents.count).bigEndian) { stream.append(contentsOf: $0) }
            stream.append(contents)
        }
        return AndroidRunnerArtifactDigest.hexDigest(of: stream)
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func modified(_ url: URL) -> Date? {
        do {
            return try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        } catch {
            debugLog("android_runner_freshness_date_unreadable")
            return nil
        }
    }

    private static func debugLog(_ message: String) {
        AndroidLog.runnerArtifact.debug("\(message, privacy: .private)")
    }
}
