import Foundation

/// Finds an installed Xcode that can drive this Mac's simulator, for Trail's own use.
///
/// Trail does not scan to pick a toolchain in general — the Xcode the person selected is a
/// statement every other Apple tool obeys, and this type is not that coming back. It runs in one
/// case only: the selected Xcode is older than the global `CoreSimulator`, which is the one
/// combination where the host frameworks no longer match the simulator, and where nothing the person could do is
/// cheap (`xcode-select -s` wants `sudo` and changes the Mac for every tool; reinstalling the
/// older package does nothing, because PackageKit refuses to downgrade a component).
///
/// What a found bundle has to clear before Trail will load code out of it, because `dlopen` of
/// SimulatorKit follows whatever the resolver returns:
///
/// 1. **Location** — directly inside `/Applications`, not anywhere a download might land.
/// 2. **Identity** — `CFBundleIdentifier` is exactly `com.apple.dt.Xcode`.
/// 3. **Signature** — the code signature chains to Apple's anchor. A bundle can claim the
///    identifier and the version in its own plist; it cannot claim Apple's anchor.
///
/// Only then does the candidate go through the resolver's ordinary `inspect`, the same one a
/// selected directory goes through. The answer is cached per instance, because verifying a
/// signature costs a subprocess and the answer cannot change without an install. Per instance
/// and not per process: the discovery is held by the resolver, which the adapter keeps for as
/// long as a session lives, so nothing is recomputed in production — while a process-wide cache
/// answered one test with another test's Mac, which is what made this suite order-dependent.
public struct IOSSimulatorXcodeDiscovery: Sendable {
    public static let applicationsDirectory = "/Applications"
    public static let xcodeBundleIdentifier = "com.apple.dt.Xcode"
    /// `codesign` reads this requirement as "signed by Apple".
    public static let appleAnchorRequirement = "anchor apple"

    public var applicationsDirectory: String
    public var contentsOfDirectory: @Sendable (String) -> [String]?
    public var readPropertyList: @Sendable (String) -> [String: Any]?
    public var signatureChainsToApple: @Sendable (String) -> Bool

    public init(
        applicationsDirectory: String = IOSSimulatorXcodeDiscovery.applicationsDirectory,
        contentsOfDirectory: @escaping @Sendable (String) -> [String]? = {
            try? FileManager.default.contentsOfDirectory(atPath: $0)
        },
        readPropertyList: @escaping @Sendable (String) -> [String: Any]? =
            IOSSimulatorToolchainResolver.readPropertyListFile,
        signatureChainsToApple: @escaping @Sendable (String) -> Bool =
            IOSSimulatorXcodeDiscovery.verifyAppleSignature
    ) {
        self.applicationsDirectory = applicationsDirectory
        self.contentsOfDirectory = contentsOfDirectory
        self.readPropertyList = readPropertyList
        self.signatureChainsToApple = signatureChainsToApple
    }

    /// The developer directory of the installed Xcode closest to `version` from above, skipping
    /// `excluding` (the one already rejected) and anything that fails the three checks.
    ///
    /// Closest from above, not newest: the simulator asks for a generation, not for the largest
    /// number on the Mac.
    public func developerDirectory(
        atLeast version: IOSSimulatorVersion,
        excluding: String? = nil
    ) -> String? {
        let key = Key(applications: applicationsDirectory, version: version, excluding: excluding)
        if let cached = cache.value(for: key) { return cached.path }

        var best: (version: IOSSimulatorVersion, path: String)?
        for entry in contentsOfDirectory(applicationsDirectory) ?? [] {
            guard entry.hasSuffix(".app") else { continue }
            let bundle = (applicationsDirectory as NSString).appendingPathComponent(entry)
            let developer = (bundle as NSString).appendingPathComponent("Contents/Developer")
            guard developer != excluding else { continue }
            guard let found = acceptedVersion(ofBundle: bundle), found >= version else { continue }
            if best == nil || found < best!.version { best = (found, developer) }
        }
        cache.store(best?.path, for: key)
        return best?.path
    }

    /// `nil` unless the bundle is an Apple-signed Xcode whose version can be read.
    private func acceptedVersion(ofBundle bundle: String) -> IOSSimulatorVersion? {
        let info = (bundle as NSString).appendingPathComponent("Contents/Info.plist")
        guard readPropertyList(info)?["CFBundleIdentifier"] as? String
            == Self.xcodeBundleIdentifier
        else { return nil }
        let versionPlist = (bundle as NSString).appendingPathComponent("Contents/version.plist")
        guard let short = readPropertyList(versionPlist)?["CFBundleShortVersionString"] as? String,
              let version = IOSSimulatorVersion(short)
        else { return nil }
        // Last, because it is the only check that costs a subprocess.
        guard signatureChainsToApple(bundle) else {
            IOSSimulatorLog.runtime.notice(
                "Ignoring \(bundle, privacy: .private): it claims to be Xcode but is not signed by Apple."
            )
            return nil
        }
        return version
    }

    /// `codesign -v -R='anchor apple'`: exit 0 only when the signature is valid AND the chain
    /// ends at Apple's root. Ad-hoc, self-signed and Developer ID bundles all fail it — verified
    /// against `Xcodes.app`, a third-party bundle that lives in `/Applications` and is correctly
    /// turned down.
    ///
    /// The requirement has to arrive as one `-R=<requirement>` argument. Passing it as a separate
    /// value makes `codesign` read it as a path ("Error reading constraint"), which fails for the
    /// wrong reason and would have quietly refused every Xcode.
    public static func verifyAppleSignature(bundle: String) -> Bool {
        (try? IOSSimulatorToolchainResolver.runTool(
            at: "/usr/bin/codesign",
            arguments: ["-v", "-R=\(appleAnchorRequirement)", bundle]
        )) != nil
    }

    // MARK: - Cache

    private struct Key: Hashable, Sendable {
        let applications: String
        let version: IOSSimulatorVersion
        let excluding: String?
    }

    private struct Answer: Sendable { let path: String? }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Key: Answer] = [:]

        func value(for key: Key) -> Answer? {
            lock.lock(); defer { lock.unlock() }
            return entries[key]
        }

        func store(_ path: String?, for key: Key) {
            lock.lock(); defer { lock.unlock() }
            entries[key] = Answer(path: path)
        }
    }

    private let cache = Cache()
}
