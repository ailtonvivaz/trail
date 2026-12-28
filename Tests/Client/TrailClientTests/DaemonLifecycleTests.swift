import Foundation
import Synchronization
import Testing
import TrailInstallation
@testable import TrailClient

#if canImport(Darwin) || canImport(Glibc)
@Suite("Client daemon lifecycle")
struct DaemonLifecycleTests {
    @Test("status reads old and new daemon registries without locking or spawning", arguments: [false, true])
    func statusNeverSpawns(hasInstallationMetadata: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(
            processID: 42,
            daemonBootID: "daemon-ready",
            hasInstallationMetadata: hasInstallationMetadata
        )
        try writeState(root: root, registry: registry)
        let launcher = StubProcessLauncher()
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        let status = await lifecycle.status()

        guard case let .running(running) = status else {
            Issue.record("Expected status to report a running daemon, got \(status)")
            return
        }
        #expect(running.daemonBootID == registry.daemonBootID)
        #expect(running.processID == registry.pid)
        #expect(running.productVersion == registry.productVersion)
        #expect(running.executable == registry.executable)
        let launchCount = await launcher.callCount()
        let healthCount = await health.callCount()
        #expect(launchCount == 0)
        #expect(healthCount == 1)
        #expect(!FileManager.default.fileExists(
            atPath: ClientDaemonStatePaths(dataDirectory: root).startupLockURL.path
        ))
    }

    @Test("status reports stale state as stopped without deleting it")
    func statusDoesNotCleanStaleState() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-stale")
        try writeState(root: root, registry: registry)
        let launcher = StubProcessLauncher()
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .mismatchProven }
        )

        #expect(await lifecycle.status() == .stopped)
        let paths = ClientDaemonStatePaths(dataDirectory: root)
        #expect(FileManager.default.fileExists(atPath: paths.registryURL.path))
        #expect(FileManager.default.fileExists(atPath: tokenURL(for: registry, paths: paths).path))
        #expect(await launcher.callCount() == 0)
        #expect(await health.callCount() == 0)
    }

    @Test("ensure reuses an authenticated healthy daemon")
    func ensureReusesHealthyDaemon() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-existing")
        try writeState(root: root, registry: registry)
        let launcher = StubProcessLauncher()
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == registry)
        #expect(state.endpoint.daemonBootID == registry.daemonBootID)
        #expect(await launcher.callCount() == 0)
        #expect(await health.callCount() == 1)
    }

    @Test("ensure starts one daemon under startup.lock and rechecks published state")
    func ensureStartsMissingDaemonOnce() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let executable = root.appendingPathComponent("bin/traild")
        let registry = try makeRegistry(processID: 43, daemonBootID: "daemon-spawned")
        let launcher = StubProcessLauncher { configured, dataDirectory, managed, _, _ in
            #expect(configured == executable)
            #expect(dataDirectory == root.standardizedFileURL)
            #expect(managed)
            try writeState(root: root, registry: registry)
        }
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) }
        let lifecycle = makeLifecycle(
            root: root,
            executable: executable,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { processID, _ in
                processID == registry.pid ? .matching : .mismatchProven
            }
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == registry)
        #expect(await launcher.callCount() == 1)
        #expect(await health.callCount() == 1)
        let acquiredLock = try ClientStartupLock.tryAcquire(
            at: ClientDaemonStatePaths(dataDirectory: root).startupLockURL
        )
        let lock = try #require(acquiredLock)
        try lock.release()
    }

    @Test("stale cleanup needs repeated mismatch proof before one replacement spawn")
    func staleCleanupIsFenced() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let stale = try makeRegistry(processID: 42, daemonBootID: "daemon-stale")
        let replacement = try makeRegistry(processID: 43, daemonBootID: "daemon-replacement")
        try writeState(root: root, registry: stale)
        let launcher = StubProcessLauncher { _, _, managed, _, _ in
            #expect(managed)
            try writeState(root: root, registry: replacement)
        }
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: replacement.daemonBootID) }
        let identity = CountingIdentityReader { processID, _ in
            processID == stale.pid ? .mismatchProven : .matching
        }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: identity
        )

        let state = try await lifecycle.ensure()

        let paths = ClientDaemonStatePaths(dataDirectory: root)
        #expect(state.registry == replacement)
        #expect(!FileManager.default.fileExists(atPath: tokenURL(for: stale, paths: paths).path))
        #expect(FileManager.default.fileExists(atPath: tokenURL(for: replacement, paths: paths).path))
        #expect(await launcher.callCount() == 1)
        #expect(identity.lookupCount(processID: stale.pid) >= 3)
    }

    @Test("matching or indeterminate identity never permits cleanup or spawn")
    func unprovenStalenessFailsClosed() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-unproven")
        try writeState(root: root, registry: registry)
        let clock = ManualClientDaemonClock()
        let launcher = StubProcessLauncher()
        let health = StubHealthChecker { _, _, _ in
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "Health is temporarily unavailable.",
                retryable: true
            )
        }
        let lifecycle = makeLifecycle(
            root: root,
            timeoutNanoseconds: 100_000_000,
            clock: clock,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        let error = await captureClientError { _ = try await lifecycle.ensure() }

        #expect(error.code == .timeout)
        #expect(await launcher.callCount() == 0)
        let paths = ClientDaemonStatePaths(dataDirectory: root)
        #expect(FileManager.default.fileExists(atPath: paths.registryURL.path))
        #expect(FileManager.default.fileExists(atPath: tokenURL(for: registry, paths: paths).path))

        let indeterminateLifecycle = makeLifecycle(
            root: root,
            timeoutNanoseconds: 100_000_000,
            clock: ManualClientDaemonClock(),
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .indeterminate("permission_denied") }
        )
        let indeterminate = await captureClientError {
            _ = try await indeterminateLifecycle.ensure()
        }
        #expect(indeterminate.code == .timeout)
        #expect(await launcher.callCount() == 0)
        #expect(FileManager.default.fileExists(atPath: paths.registryURL.path))
    }

    @Test("authentication rotates once and never enters an auth retry loop", arguments: [true, false])
    func authenticationHasOneRotation(successAfterRotation: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-auth")
        try writeState(root: root, registry: registry)
        let health = StubHealthChecker { _, _, call in
            if call == 1 || !successAfterRotation {
                throw TrailClientError(
                    code: .unauthenticated,
                    message: "The daemon credential was rejected."
                )
            }
            return makeHealth(bootID: registry.daemonBootID)
        }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: StubProcessLauncher(),
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        if successAfterRotation {
            let state = try await lifecycle.ensure()
            #expect(state.registry == registry)
        } else {
            let error = await captureClientError { _ = try await lifecycle.ensure() }
            #expect(error.code == .unauthenticated)
        }
        #expect(await health.callCount() == 2)
    }

    @Test("one total deadline includes a late health response")
    func totalDeadlineRejectsLateHealth() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-late")
        try writeState(root: root, registry: registry)
        let clock = ManualClientDaemonClock()
        let health = StubHealthChecker { _, timeout, _ in
            #expect(timeout == 100_000_000)
            clock.advance(by: timeout)
            return makeHealth(bootID: registry.daemonBootID)
        }
        let lifecycle = makeLifecycle(
            root: root,
            timeoutNanoseconds: 100_000_000,
            clock: clock,
            launcher: StubProcessLauncher(),
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        let error = await captureClientError { _ = try await lifecycle.ensure() }

        #expect(error.code == .timeout)
        #expect(await health.callCount() == 1)
    }

    @Test("startup lock contention is bounded and never bypassed")
    func startupLockContentionTimesOut() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = ClientDaemonStatePaths(dataDirectory: root)
        let acquiredCompetingLock = try ClientStartupLock.tryAcquire(at: paths.startupLockURL)
        let competingLock = try #require(acquiredCompetingLock)
        defer {
            do {
                try competingLock.release()
            } catch {
                Issue.record("Failed to release competing startup lock: \(error)")
            }
        }
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root,
            timeoutNanoseconds: 100_000_000,
            clock: ManualClientDaemonClock(),
            launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: "unused") },
            identity: StubIdentityReader { _, _ in .matching }
        )

        let error = await captureClientError { _ = try await lifecycle.ensure() }

        #expect(error.code == .timeout)
        #expect(await launcher.callCount() == 0)
    }

    @Test("existingEndpoint verifies identity but never probes health or starts")
    func existingEndpointIsReadOnly() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-existing")
        try writeState(root: root, registry: registry)
        let launcher = StubProcessLauncher()
        let health = StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) }
        let matching = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .matching }
        )

        let state = try #require(try await matching.existingEndpoint())
        #expect(state.registry == registry)
        #expect(await launcher.callCount() == 0)
        #expect(await health.callCount() == 0)

        let stale = makeLifecycle(
            root: root,
            launcher: launcher,
            health: health,
            identity: StubIdentityReader { _, _ in .mismatchProven }
        )
        #expect(try await stale.existingEndpoint() == nil)
        #expect(FileManager.default.fileExists(
            atPath: ClientDaemonStatePaths(dataDirectory: root).registryURL.path
        ))
    }

    @Test("registry parsing enforces the canonical token path and process identity")
    func registryUsesCanonicalContract() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let invalid = try makeRegistry(
            processID: 42,
            daemonBootID: "daemon-invalid",
            processStartIdentity: "darwin:43:100:1",
            tokenRelativePath: "credentials/nested/daemon-invalid.token"
        )
        try writeState(root: root, registry: invalid, tokenRelativePath: invalid.tokenRelativePath)

        #expect(throws: TrailClientError.self) {
            _ = try ClientDaemonStateStore(
                paths: ClientDaemonStatePaths(dataDirectory: root)
            ).loadRegistry()
        }
    }

    @Test("a loaded endpoint carries the daemon's registered protocol, never a negotiated one")
    func loadedEndpointKeepsRegisteredProtocol() throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let store = ClientDaemonStateStore(
            paths: ClientDaemonStatePaths(dataDirectory: root)
        )

        let current = TrailProtocolVersion.current
        let future = try makeRegistry(
            processID: 43,
            daemonBootID: "daemon-future",
            protocolVersion: TrailProtocolVersion(
                major: current.major,
                minor: current.minor + 1
            )
        )
        try writeState(root: root, registry: future)
        #expect(try store.load(exactly: future).endpoint.protocolVersion == future.protocolVersion)
    }

    @Test(
        "registry parsing rejects noncanonical process identities",
        arguments: [
            "darwin:042:100:1",
            "darwin:42:0100:1",
            "darwin:42:100:1000000",
            "linux:042:100",
            "linux:42:0100",
        ]
    )
    func registryRejectsNoncanonicalProcessIdentity(identity: String) throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(
            processID: 42,
            daemonBootID: "daemon-invalid-identity",
            processStartIdentity: identity
        )
        try writeState(root: root, registry: registry)

        #expect(throws: TrailClientError.self) {
            _ = try ClientDaemonStateStore(
                paths: ClientDaemonStatePaths(dataDirectory: root)
            ).loadRegistry()
        }
    }

    @Test(
        "credential parsing accepts only the daemon's exact lowercase hex encoding",
        arguments: [
            String(repeating: "a", count: 63),
            String(repeating: "a", count: 65),
            String(repeating: "A", count: 64),
            String(repeating: "g", count: 64),
            String(repeating: "a", count: 64) + "\n",
        ]
    )
    func credentialUsesCanonicalEncoding(invalidToken: String) throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 42, daemonBootID: "daemon-token")
        try writeState(root: root, registry: registry, tokenValue: invalidToken)

        #expect(throws: TrailClientError.self) {
            _ = try ClientDaemonStateStore(
                paths: ClientDaemonStatePaths(dataDirectory: root)
            ).load(exactly: registry)
        }
    }
    @Test("a daemon from this same build is reused, never replaced")
    func sameBuildIsReused() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 60, daemonBootID: "daemon-same", buildIdentity: "uuid:aa")
        try writeState(root: root, registry: registry)
        let launcher = StubProcessLauncher()
        let replacer = StubReplacer(expected: "uuid:aa")
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == registry)
        #expect(await launcher.callCount() == 0)
        #expect(replacer.shutdownRequests() == 0)
    }

    @Test(
        "a daemon from another build, or too old to say, is asked to stop and replaced by ours",
        arguments: ["uuid:old", nil] as [String?]
    )
    func otherBuildIsReplaced(running: String?) async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = ClientDaemonStatePaths(dataDirectory: root)
        let old = try makeRegistry(processID: 61, daemonBootID: "daemon-old", buildIdentity: running)
        let new = try makeRegistry(processID: 62, daemonBootID: "daemon-new", buildIdentity: "uuid:ours")
        try writeState(root: root, registry: old)
        let gone = Mutex(false)
        let replacer = StubReplacer(expected: "uuid:ours") {
            // The old daemon shuts down as asked and removes its own registry on the way out.
            gone.withLock { $0 = true }
            try? FileManager.default.removeItem(at: paths.registryURL)
        }
        let launcher = StubProcessLauncher { _, _, _, _, _ in try writeState(root: root, registry: new) }
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: StubHealthChecker { endpoint, _, _ in makeHealth(bootID: endpoint.daemonBootID) },
            identity: StubIdentityReader { processID, _ in
                switch processID {
                case old.pid: gone.withLock { $0 } ? .mismatchProven : .matching
                case new.pid: .matching
                default: .mismatchProven
                }
            },
            replacer: replacer
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == new)
        #expect(replacer.shutdownRequests() == 1)
        #expect(replacer.retirements().isEmpty)
        #expect(replacer.terminated().isEmpty)
        #expect(await launcher.callCount() == 1)
    }

    @Test("only the implicit development profile of this daemon is isolated")
    func isolatedDevelopmentProfile() throws {
        let home = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(home) }
        let daemon = home.appendingPathComponent("build/traild")
        func profile(_ executable: URL, development: Bool = true) -> URL {
            TrailDataHome.resolve(
                environment: [:], homeDirectory: home,
                daemonExecutable: executable, development: development
            )
        }
        func isolated(_ directory: URL, environment: [String: String] = [:]) -> Bool {
            DaemonLifecycle.isDevelopmentProfile(
                configuration: TrailClientConfiguration(dataDirectory: directory, daemonExecutable: daemon),
                environment: environment, homeDirectory: home
            )
        }
        let own = profile(daemon)
        #expect(isolated(own))
        #expect(!isolated(own, environment: [TrailProduct.homeEnvironmentKey: own.path]))
        #expect(!isolated(profile(daemon, development: false)))
        #expect(!isolated(profile(home.appendingPathComponent("other/traild"))))
        #expect(!isolated(home))
    }

    @Test("a development profile redirected to a shared daemon never forces shutdown")
    func redirectedProfileNegotiatesRetirement() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let shared = root.appendingPathComponent("shared", isDirectory: true)
        let redirected = root.appendingPathComponent("profile", isDirectory: true)
        let old = try makeRegistry(processID: 63, daemonBootID: "daemon-shared", buildIdentity: "uuid:old")
        try writeState(root: shared, registry: old)
        let launcher = StubProcessLauncher()
        let replacer = StubReplacer(expected: "uuid:ours", retirementError: Self.busy)
        let lifecycle = makeLifecycle(
            root: redirected, timeoutNanoseconds: 20_000_000_000, launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: old.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer, development: true
        )
        try FileManager.default.createSymbolicLink(at: redirected, withDestinationURL: shared)

        let state = try await lifecycle.ensure()
        #expect(state.notice == .daemonBusy)
        #expect(replacer.retirements() == [old.protocolVersion])
        #expect(replacer.shutdownRequests() == 0)
        #expect(replacer.terminated().isEmpty)
        #expect(await launcher.callCount() == 0)
    }

    @Test("a daemon from another build that ignores the request gets SIGTERM after the grace period")
    func stubbornDaemonIsTerminated() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let old = try makeRegistry(processID: 63, daemonBootID: "daemon-stubborn", buildIdentity: "uuid:old")
        let new = try makeRegistry(processID: 64, daemonBootID: "daemon-new", buildIdentity: "uuid:ours")
        try writeState(root: root, registry: old)
        let replacer = StubReplacer(expected: "uuid:ours")
        let launcher = StubProcessLauncher { _, _, _, _, _ in try writeState(root: root, registry: new) }
        let lifecycle = makeLifecycle(
            root: root,
            timeoutNanoseconds: 20_000_000_000,
            launcher: launcher,
            health: StubHealthChecker { endpoint, _, _ in makeHealth(bootID: endpoint.daemonBootID) },
            identity: StubIdentityReader { processID, _ in
                switch processID {
                case old.pid: replacer.terminated().contains(old.pid) ? .mismatchProven : .matching
                case new.pid: .matching
                default: .mismatchProven
                }
            },
            replacer: replacer
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == new)
        #expect(replacer.terminated() == [old.pid])
        #expect(await launcher.callCount() == 1)
    }

    @Test("without a build to expect, the running daemon is kept")
    func unknownExpectationKeepsDaemon() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 65, daemonBootID: "daemon-kept", buildIdentity: "uuid:x")
        try writeState(root: root, registry: registry)
        let replacer = StubReplacer(expected: nil)
        let lifecycle = makeLifecycle(
            root: root,
            launcher: StubProcessLauncher(),
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer,
            development: true
        )

        #expect(try await lifecycle.ensure().registry == registry)
        #expect(replacer.shutdownRequests() == 0)
    }

    @Test("A release client reports the path of its unreadable daemon")
    func unreadableReleaseDaemon() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let executable = root.appendingPathComponent("missing-traild")
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root,
            executable: executable,
            launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: "unused") },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: StubReplacer(expected: nil),
            development: false
        )

        let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }
        #expect(error?.code == .daemonUnavailable)
        #expect(error?.details.contains { $0.key == "reason" && $0.value == "own_daemon_unreadable" } == true)
        #expect(error?.details.contains { $0.key == "executable" && $0.value == executable.path } == true)
        #expect(await launcher.callCount() == 0)
    }

    @Test("status still reports the daemon when this release client's own traild is unreadable")
    func statusWithUnreadableOwnDaemon() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let lifecycle = makeLifecycle(
            root: root,
            executable: root.appendingPathComponent("missing-traild"),
            launcher: StubProcessLauncher(),
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: "daemon-kept") },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: StubReplacer(expected: nil),
            development: false
        )
        #expect(await lifecycle.status() == .stopped)

        let registry = try makeRegistry(processID: 66, daemonBootID: "daemon-kept", buildIdentity: "uuid:x")
        try writeState(root: root, registry: registry)
        guard case .running = await lifecycle.status() else {
            Issue.record("A live daemon must read as running")
            return
        }
    }

    @Test("a client whose traild was rebuilt on disk leaves the new build's daemon alone and stops")
    func replacedClientLeavesNewerDaemonAlone() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let first = try makeRegistry(processID: 67, daemonBootID: "daemon-ours", buildIdentity: "uuid:old")
        let newer = try makeRegistry(processID: 68, daemonBootID: "daemon-newer", buildIdentity: "uuid:new")
        try writeState(root: root, registry: first)
        let replacer = StubReplacer(onDisk: ["uuid:old", "uuid:new"])
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: StubHealthChecker { endpoint, _, _ in makeHealth(bootID: endpoint.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer
        )
        #expect(try await lifecycle.ensure().registry == first)

        // A rebuild replaced traild on disk and the new build's client brought its daemon up.
        try writeState(root: root, registry: newer)
        let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }

        #expect(error?.code == .daemonUnavailable)
        #expect(error?.retryable == false)
        #expect(error?.details.contains(.init(key: "reason", value: "client_build_replaced")) == true)
        #expect(replacer.shutdownRequests() == 0)
        #expect(replacer.terminated().isEmpty)
        #expect(await launcher.callCount() == 0)
    }

    @Test("a client whose traild was rebuilt on disk does not start the new build itself")
    func replacedClientDoesNotLaunch() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let first = try makeRegistry(processID: 69, daemonBootID: "daemon-ours", buildIdentity: "uuid:old")
        try writeState(root: root, registry: first)
        let replacer = StubReplacer(onDisk: ["uuid:old", "uuid:new"])
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root,
            launcher: launcher,
            health: StubHealthChecker { endpoint, _, _ in makeHealth(bootID: endpoint.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer
        )
        #expect(try await lifecycle.ensure().registry == first)

        // The daemon went away (restart, rebuild) and no one started another yet.
        try FileManager.default.removeItem(at: ClientDaemonStatePaths(dataDirectory: root).registryURL)
        let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }

        #expect(error?.details.contains(.init(key: "reason", value: "client_build_replaced")) == true)
        #expect(await launcher.callCount() == 0)
    }

    // MARK: Coexistence rule (release mode)

    private static let clientVersion = TrailProductVersion("1.2.0")

    private func coexistenceClient(minor: UInt16 = TrailProtocolVersion.current.minor) -> DaemonCoexistence.Side {
        .init(
            productVersion: Self.clientVersion,
            protocolMajor: TrailProtocolVersion.current.major,
            protocolMinor: minor,
            buildIdentity: "uuid:ours",
            executable: "/opt/homebrew/Cellar/trail/1.2.0/bin/trail"
        )
    }

    private func existingExecutable(_ root: URL) throws -> String {
        let url = root.appendingPathComponent("daemon-traild")
        try Data().write(to: url)
        return url.path
    }

    /// A daemon executable still on disk as the daemon launched it: its identity is the one the
    /// registry holds, so the version rules (not `replacedOnDisk`) decide.
    private func runningDaemonExecutable(_ root: URL) throws -> (path: String, identity: String) {
        let path = try existingExecutable(root)
        return (path, try #require(TrailBuildIdentity.of(executableAt: URL(fileURLWithPath: path))))
    }

    @Test("a newer daemon with the same protocol minor is used and surfaces a notice")
    func newerDaemonSameMinorIsUsedWithNotice() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let daemonExecutable = try runningDaemonExecutable(root)
        let registry = try makeRegistry(
            processID: 80, daemonBootID: "daemon-newer", buildIdentity: daemonExecutable.identity,
            productVersion: TrailProductVersion("1.3.0"), executable: daemonExecutable.path
        )
        try writeState(root: root, registry: registry)
        let replacer = StubReplacer(expected: "uuid:ours", clientSide: coexistenceClient())
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root, launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer, development: false
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == registry)
        #expect(state.notice == .newerDaemon)
        #expect(replacer.shutdownRequests() == 0)
        #expect(replacer.retirements().isEmpty)
        #expect(await launcher.callCount() == 0)
    }

    @Test("a newer daemon with another protocol minor blocks with the channel remedy")
    func newerDaemonOtherMinorBlocks() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let daemonExecutable = try runningDaemonExecutable(root)
        let registry = try makeRegistry(
            processID: 81, daemonBootID: "daemon-newer", buildIdentity: daemonExecutable.identity,
            productVersion: TrailProductVersion("1.3.0"), executable: daemonExecutable.path
        )
        try writeState(root: root, registry: registry)
        let replacer = StubReplacer(
            expected: "uuid:ours",
            clientSide: coexistenceClient(minor: TrailProtocolVersion.current.minor - 1)
        )
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root, launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer, development: false
        )

        let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }

        #expect(error?.code == .daemonUnavailable)
        #expect(error?.retryable == false)
        #expect(error?.details.contains(.init(key: "reason", value: "newer_daemon_running")) == true)
        #expect(error?.details.contains(.init(key: "clientChannel", value: "homebrew")) == true)
        #expect(error?.details.contains(.init(key: "remedy", value: "brew upgrade trail")) == true)
        #expect(error?.message.contains("brew upgrade") == true)
        #expect(replacer.shutdownRequests() == 0)
        #expect(await launcher.callCount() == 0)
    }

    @Test("a daemon with a higher protocol major blocks")
    func higherProtocolMajorBlocks() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let daemonExecutable = try runningDaemonExecutable(root)
        let registry = try makeRegistry(
            processID: 82, daemonBootID: "daemon-major", protocolVersion: .init(major: 2, minor: 0),
            buildIdentity: daemonExecutable.identity, productVersion: TrailProductVersion("2.0.0"),
            executable: daemonExecutable.path
        )
        try writeState(root: root, registry: registry)
        let replacer = StubReplacer(expected: "uuid:ours", clientSide: coexistenceClient())
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root, launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer, development: false
        )

        let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }

        #expect(error?.details.contains(.init(key: "reason", value: "newer_daemon_running")) == true)
        #expect(error?.retryable == false)
        #expect(replacer.shutdownRequests() == 0)
        #expect(await launcher.callCount() == 0)
    }

    enum ReplaceCase: CaseIterable, CustomTestStringConvertible {
        case older, olderProtocol, orphan, noProductVersion
        var testDescription: String { "\(self)" }
    }

    @Test("an older, orphaned or version-less daemon is replaced", arguments: ReplaceCase.allCases)
    func staleDaemonIsReplaced(kind: ReplaceCase) async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let paths = ClientDaemonStatePaths(dataDirectory: root)
        let existing = try existingExecutable(root)
        let old: ClientDaemonRegistry
        switch kind {
        case .older:
            old = try makeRegistry(
                processID: 90, daemonBootID: "daemon-old", buildIdentity: "uuid:theirs",
                productVersion: TrailProductVersion("1.1.0"), executable: existing)
        case .olderProtocol:
            old = try makeRegistry(
                processID: 90, daemonBootID: "daemon-old", protocolVersion: Self.previousProtocol,
                buildIdentity: "uuid:theirs", productVersion: TrailProductVersion("1.1.0"))
        case .orphan:
            old = try makeRegistry(
                processID: 90, daemonBootID: "daemon-old", buildIdentity: "uuid:theirs",
                productVersion: TrailProductVersion("9.9.9"), executable: root.appendingPathComponent("gone").path)
        case .noProductVersion:
            old = try makeRegistry(processID: 90, daemonBootID: "daemon-old", buildIdentity: "uuid:theirs")
        }
        let new = try makeRegistry(processID: 91, daemonBootID: "daemon-new", buildIdentity: "uuid:ours")
        try writeState(root: root, registry: old)
        let gone = Mutex(false)
        let replacer = StubReplacer(expected: "uuid:ours", clientSide: coexistenceClient()) {
            gone.withLock { $0 = true }
            try? FileManager.default.removeItem(at: paths.registryURL)
        }
        let launcher = StubProcessLauncher { _, _, _, _, _ in try writeState(root: root, registry: new) }
        let lifecycle = makeLifecycle(
            root: root, launcher: launcher,
            health: StubHealthChecker { endpoint, _, _ in makeHealth(bootID: endpoint.daemonBootID) },
            identity: StubIdentityReader { processID, _ in
                switch processID {
                case old.pid: gone.withLock { $0 } ? .mismatchProven : .matching
                case new.pid: .matching
                default: .mismatchProven
                }
            },
            replacer: replacer, development: false
        )

        let state = try await lifecycle.ensure()

        #expect(state.registry == new)
        #expect(state.notice == nil)
        #expect(replacer.shutdownRequests() == 0)
        #expect(replacer.retirements() == [old.protocolVersion])
        #expect(replacer.terminated().isEmpty)
        #expect(await launcher.callCount() == 1)
    }

    private static let previousProtocol = TrailProtocolVersion(
        major: TrailProtocolVersion.current.major, minor: TrailProtocolVersion.current.minor - 1
    )
    private static let busy = TrailClientError(
        code: .daemonUnavailable, message: "Busy", retryable: true,
        details: [.init(key: "reason", value: "daemon_busy")]
    )

    @Test("release reuses a busy compatible daemon only after health confirms its boot", arguments: [true, false])
    func busyDaemonRequiresVerifiedHealth(matching: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let old = try makeRegistry(processID: 90, daemonBootID: "daemon-old", buildIdentity: "uuid:theirs")
        try writeState(root: root, registry: old)
        let replacer = StubReplacer(
            expected: "uuid:ours", clientSide: coexistenceClient(), retirementError: Self.busy
        )
        let launcher = StubProcessLauncher()
        let lifecycle = makeLifecycle(
            root: root, launcher: launcher,
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: matching ? old.daemonBootID : "wrong-boot") },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer, development: false
        )

        if matching {
            let state = try await lifecycle.ensure()
            #expect(state.registry == old)
            #expect(state.notice == .daemonBusy)
            #expect(replacer.retirements() == [old.protocolVersion])
        } else {
            let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }
            #expect(error?.details.contains(.init(key: "reason", value: "daemon_boot_identity_mismatch")) == true)
            #expect(replacer.retirements().isEmpty)
        }
        #expect(replacer.shutdownRequests() == 0)
        #expect(replacer.terminated().isEmpty)
        #expect(await launcher.callCount() == 0)
    }

    @Test("release never forces retirement or starts a second daemon")
    func retirementFailurePreservesExplicitStop() async throws {
        let deferred = "daemon_replacement_deferred"
        let refused = TrailClientError(
            code: .forbidden, message: "Refused", details: [.init(key: "reason", value: "daemon_busy")]
        )
        let cases: [(TrailProtocolVersion, TrailClientError?, String)] = [
            (Self.previousProtocol, Self.busy, "daemon_busy"),
            (Self.previousProtocol, .init(code: .capabilityUnavailable, message: "No route"), deferred),
            (.current, .init(code: .timeout, message: "Timeout", retryable: true), deferred),
            (.current, refused, deferred),
            // Retirement accepted but the process still exists past the development grace period.
            (.current, nil, "daemon_replacement_timed_out"),
        ]
        for (version, refusal, reason) in cases {
            let root = try makeTemporaryDirectory()
            defer { removeTemporaryDirectory(root) }
            let old = try makeRegistry(
                processID: 90, daemonBootID: "daemon-old", protocolVersion: version, buildIdentity: "uuid:theirs"
            )
            try writeState(root: root, registry: old)
            let replacer = StubReplacer(
                expected: "uuid:ours", clientSide: coexistenceClient(), retirementError: refusal
            )
            let launcher = StubProcessLauncher()
            let lifecycle = makeLifecycle(
                root: root, timeoutNanoseconds: 20_000_000_000, launcher: launcher,
                health: StubHealthChecker { _, _, _ in makeHealth(bootID: old.daemonBootID) },
                identity: StubIdentityReader { _, _ in .matching },
                replacer: replacer, development: false
            )

            let error = await #expect(throws: TrailClientError.self) { try await lifecycle.ensure() }
            #expect(error?.code == .daemonUnavailable)
            #expect(error?.retryable == false)
            #expect(error?.details.contains(.init(key: "reason", value: reason)) == true)
            if reason == deferred {
                #expect(error?.message.contains("trail daemon stop") == true)
            }
            #expect(replacer.retirements() == [version])
            #expect(replacer.shutdownRequests() == 0)
            #expect(replacer.terminated().isEmpty)
            #expect(await launcher.callCount() == 0)
            let existing = try await lifecycle.existingEndpoint()
            #expect(existing?.registry == old)
        }
    }

    @Test("status reports another build's daemon as running and leaves it alone")
    func statusLeavesForeignDaemonAlone() async throws {
        let root = try makeTemporaryDirectory()
        defer { removeTemporaryDirectory(root) }
        let registry = try makeRegistry(processID: 66, daemonBootID: "daemon-other", buildIdentity: "uuid:old")
        try writeState(root: root, registry: registry)
        let replacer = StubReplacer(expected: "uuid:ours")
        let lifecycle = makeLifecycle(
            root: root,
            launcher: StubProcessLauncher(),
            health: StubHealthChecker { _, _, _ in makeHealth(bootID: registry.daemonBootID) },
            identity: StubIdentityReader { _, _ in .matching },
            replacer: replacer
        )

        guard case let .running(daemon) = await lifecycle.status() else {
            Issue.record("expected a running daemon")
            return
        }
        #expect(daemon.processID == registry.pid)
        #expect(replacer.shutdownRequests() == 0)
    }
}

private final class StubReplacer: ClientDaemonReplacing, Sendable {
    private let onDisk: Mutex<[String?]>
    private let onShutdown: @Sendable () -> Void
    private let retirementError: TrailClientError?
    private let retirementRequests = Mutex<[TrailProtocolVersion]>([])
    private let state = Mutex<(requests: Int, terminated: [Int32])>((0, []))

    private let client: DaemonCoexistence.Side?

    init(
        expected: String?,
        clientSide: DaemonCoexistence.Side? = nil,
        retirementError: TrailClientError? = nil,
        onShutdown: @escaping @Sendable () -> Void = {}
    ) {
        self.onDisk = Mutex([expected])
        self.client = clientSide
        self.retirementError = retirementError
        self.onShutdown = onShutdown
    }

    /// The traild on disk reads as each of `onDisk` in turn, then stays at the last one: a rebuild
    /// in place between reads.
    init(onDisk: [String?]) {
        self.onDisk = Mutex(onDisk)
        self.client = nil
        self.retirementError = nil
        self.onShutdown = {}
    }

    func clientSide(configuredExecutable: URL?, buildIdentity: String?) -> DaemonCoexistence.Side {
        client ?? .init(
            productVersion: .current,
            protocolMajor: TrailProtocolVersion.current.major,
            protocolMinor: TrailProtocolVersion.current.minor,
            buildIdentity: buildIdentity,
            executable: configuredExecutable?.path
        )
    }

    func expectedBuildIdentity(configuredExecutable _: URL?) -> String? {
        onDisk.withLock { reads in reads.count > 1 ? reads.removeFirst() : reads[0] }
    }

    func requestShutdown(endpoint _: DaemonEndpoint, timeoutNanoseconds _: UInt64) async throws {
        state.withLock { $0.requests += 1 }
        onShutdown()
    }

    func requestRetirement(endpoint: DaemonEndpoint, timeoutNanoseconds _: UInt64) async throws {
        retirementRequests.withLock { $0.append(endpoint.protocolVersion) }
        if let retirementError { throw retirementError }
        onShutdown()
    }

    func terminate(processID: Int32) {
        state.withLock { $0.terminated.append(processID) }
    }

    func shutdownRequests() -> Int { state.withLock { $0.requests } }
    func retirements() -> [TrailProtocolVersion] { retirementRequests.withLock { $0 } }
    func terminated() -> [Int32] { state.withLock { $0.terminated } }
}

private final class ManualClientDaemonClock: ClientDaemonClock, Sendable {
    private let time = Mutex<UInt64>(0)

    func now() -> UInt64 { time.withLock { $0 } }

    func sleep(untilMonotonicNanoseconds deadline: UInt64) async throws {
        try Task.checkCancellation()
        time.withLock { current in current = max(current, deadline) }
    }

    func advance(by nanoseconds: UInt64) {
        time.withLock { current in
            let (advanced, overflow) = current.addingReportingOverflow(nanoseconds)
            current = overflow ? UInt64.max : advanced
        }
    }
}

private struct StubIdentityReader: ClientProcessIdentityReading {
    let handler: @Sendable (Int32, String) -> ClientProcessIdentityEvidence

    init(_ handler: @escaping @Sendable (Int32, String) -> ClientProcessIdentityEvidence) {
        self.handler = handler
    }

    func evidence(
        processID: Int32,
        expectedStartIdentity: String
    ) throws -> ClientProcessIdentityEvidence {
        handler(processID, expectedStartIdentity)
    }
}

private final class CountingIdentityReader: ClientProcessIdentityReading, Sendable {
    private let counts = Mutex<[Int32: Int]>([:])
    private let handler: @Sendable (Int32, String) -> ClientProcessIdentityEvidence

    init(_ handler: @escaping @Sendable (Int32, String) -> ClientProcessIdentityEvidence) {
        self.handler = handler
    }

    func evidence(
        processID: Int32,
        expectedStartIdentity: String
    ) throws -> ClientProcessIdentityEvidence {
        counts.withLock { $0[processID, default: 0] += 1 }
        return handler(processID, expectedStartIdentity)
    }

    func lookupCount(processID: Int32) -> Int {
        counts.withLock { $0[processID, default: 0] }
    }
}

private actor StubProcessLauncher: ClientDaemonProcessLaunching {
    struct Call: Sendable {
        let configuredExecutable: URL?
        let dataDirectory: URL
        let managedByClient: Bool
        let timeoutNanoseconds: UInt64
    }

    private var calls: [Call] = []
    private let handler: @Sendable (URL?, URL, Bool, UInt64, Int) async throws -> Void

    init(
        handler: @escaping @Sendable (URL?, URL, Bool, UInt64, Int) async throws -> Void = {
            _, _, _, _, _ in
        }
    ) {
        self.handler = handler
    }

    func launch(
        configuredExecutable: URL?,
        dataDirectory: URL,
        managedByClient: Bool,
        timeoutNanoseconds: UInt64
    ) async throws {
        calls.append(Call(
            configuredExecutable: configuredExecutable,
            dataDirectory: dataDirectory,
            managedByClient: managedByClient,
            timeoutNanoseconds: timeoutNanoseconds
        ))
        try await handler(
            configuredExecutable,
            dataDirectory,
            managedByClient,
            timeoutNanoseconds,
            calls.count
        )
    }

    func callCount() -> Int { calls.count }
}

private actor StubHealthChecker: ClientDaemonHealthChecking {
    private var calls: [(DaemonEndpoint, UInt64)] = []
    private let handler: @Sendable (DaemonEndpoint, UInt64, Int) async throws -> DaemonHealth

    init(
        _ handler: @escaping @Sendable (DaemonEndpoint, UInt64, Int) async throws -> DaemonHealth
    ) {
        self.handler = handler
    }

    func health(
        endpoint: DaemonEndpoint,
        timeoutNanoseconds: UInt64
    ) async throws -> DaemonHealth {
        calls.append((endpoint, timeoutNanoseconds))
        return try await handler(endpoint, timeoutNanoseconds, calls.count)
    }

    func callCount() -> Int { calls.count }
}

private func makeLifecycle(
    root: URL,
    executable: URL? = nil,
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    clock: any ClientDaemonClock = ManualClientDaemonClock(),
    launcher: any ClientDaemonProcessLaunching,
    health: any ClientDaemonHealthChecking,
    identity: any ClientProcessIdentityReading,
    replacer: (any ClientDaemonReplacing)? = nil,
    development: Bool = true
) -> DaemonLifecycle {
    DaemonLifecycle(
        configuration: TrailClientConfiguration(
            dataDirectory: root,
            daemonExecutable: executable,
            ensureTimeoutNanoseconds: timeoutNanoseconds
        ),
        clock: clock,
        identityReader: identity,
        processLauncher: launcher,
        healthChecker: health,
        replacer: replacer,
        isolatedDevelopment: development
    )
}

private func makeRegistry(
    processID: Int32,
    daemonBootID: String,
    processStartIdentity: String? = nil,
    tokenRelativePath: String? = nil,
    protocolVersion: TrailProtocolVersion = .current,
    buildIdentity: String? = nil,
    hasInstallationMetadata: Bool = false,
    productVersion: TrailProductVersion? = nil,
    executable: String? = nil
) throws -> ClientDaemonRegistry {
    let baseURL = try #require(URL(string: "http://127.0.0.1:43179"))
    return ClientDaemonRegistry(
        schemaVersion: ClientDaemonRegistry.currentSchemaVersion,
        protocolVersion: protocolVersion,
        pid: processID,
        processStartIdentity: processStartIdentity ?? "darwin:\(processID):100:1",
        daemonBootID: daemonBootID,
        baseURL: baseURL,
        canonicalHost: "127.0.0.1:43179",
        tokenRelativePath: tokenRelativePath ?? "credentials/\(daemonBootID).token",
        createdAt: Date(timeIntervalSince1970: 1_786_089_600),
        readyAt: Date(timeIntervalSince1970: 1_786_089_601),
        buildIdentity: buildIdentity,
        productVersion: productVersion ?? (hasInstallationMetadata ? .current : nil),
        executable: executable ?? (hasInstallationMetadata ? "/opt/trail/traild" : nil)
    )
}

private func makeHealth(bootID: String) -> DaemonHealth {
    DaemonHealth(
        daemonBootID: bootID,
        adapters: [],
        metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr-health")
    )
}

private func writeState(
    root: URL,
    registry: ClientDaemonRegistry,
    tokenRelativePath: String? = nil,
    tokenValue: String = String(repeating: "a", count: 64)
) throws {
    let paths = ClientDaemonStatePaths(dataDirectory: root)
    try FileManager.default.createDirectory(
        at: paths.credentialsDirectory,
        withIntermediateDirectories: true
    )
    try setPermissions(0o700, at: paths.runtimeDirectory)
    try setPermissions(0o700, at: paths.credentialsDirectory)

    let relativePath = tokenRelativePath ?? registry.tokenRelativePath
    let token = paths.runtimeDirectory.appendingPathComponent(relativePath)
    try FileManager.default.createDirectory(
        at: token.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try Data(tokenValue.utf8).write(to: token)
    try setPermissions(0o600, at: token)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(registry).write(to: paths.registryURL)
    try setPermissions(0o600, at: paths.registryURL)
}

private func tokenURL(
    for registry: ClientDaemonRegistry,
    paths: ClientDaemonStatePaths
) -> URL {
    paths.runtimeDirectory.appendingPathComponent(registry.tokenRelativePath)
}

private func setPermissions(_ permissions: Int, at url: URL) throws {
    try FileManager.default.setAttributes(
        [.posixPermissions: NSNumber(value: permissions)],
        ofItemAtPath: url.path
    )
}

private func captureClientError(
    _ operation: () async throws -> Void
) async -> TrailClientError {
    do {
        try await operation()
        Issue.record("Expected a TrailClientError, but the operation succeeded.")
        return TrailClientError(code: .internal, message: "missing_expected_error")
    } catch let error as TrailClientError {
        return error
    } catch {
        Issue.record("Expected TrailClientError, got \(error)")
        return TrailClientError(code: .internal, message: "unexpected_error_type")
    }
}

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "trail-client-lifecycle-tests-\(UUID().uuidString)",
        isDirectory: true
    )
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory.standardizedFileURL
}

private func removeTemporaryDirectory(_ directory: URL) {
    do {
        try FileManager.default.removeItem(at: directory)
    } catch {
        Issue.record("Failed to remove test directory \(directory.path): \(error)")
    }
}
#else
@Suite("Client daemon lifecycle without host transport")
struct UnsupportedDaemonLifecycleTests {
    @Test("ensure fails explicitly when the host transport is unavailable")
    func ensureFailsExplicitly() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "trail-client-unsupported-lifecycle",
            isDirectory: true
        )
        let lifecycle = DaemonLifecycle(configuration: TrailClientConfiguration(
            dataDirectory: root,
            ensureTimeoutNanoseconds: 1_000_000
        ))

        do {
            _ = try await lifecycle.ensure()
            Issue.record("Expected host_transport_unavailable, but ensure succeeded.")
        } catch let error as TrailClientError {
            #expect(error.code == .hostTransportUnavailable)
        } catch {
            Issue.record("Expected TrailClientError, got \(error)")
        }
    }
}
#endif
