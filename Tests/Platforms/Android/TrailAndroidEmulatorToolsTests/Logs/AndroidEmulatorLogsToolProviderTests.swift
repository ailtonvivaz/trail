import Foundation
import Testing
import TrailAndroidEmulator
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@Suite("Android Emulator logs Tool")
struct AndroidEmulatorLogsToolProviderTests {
    @Test("Device backfill uses bounded threadtime logcat and parses structured entries")
    func readsDeviceBackfill() async throws {
        let clockArguments = Self.clockArguments
        let logArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "logcat", "-d", "-v", "threadtime", "-t", "993.500",
        ]
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(clockArguments): [.output("1000.500\n")],
            observabilityCommandKey(logArguments): [
                .output(
                    "01-02 03:04:05.678  123  456 I App: hello\n"
                        + "01-02 03:04:05.679  123  456 E App: failed\n",
                ),
            ],
        ]) { fixture in
            let payload = try await fixture.provider.readLogBackfill(
                LogBackfillRequest(scope: .device, limit: 2, lookbackSeconds: 7),
                for: fixture.context,
            )

            #expect(payload.entries.map(\.message) == ["hello", "failed"])
            #expect(payload.entries.map(\.severity) == [.info, .error])
            #expect(!payload.truncated)
            let commands = await fixture.executor.commands
            let logCommand = commands.first { $0.arguments == logArguments }
            #expect(logCommand?.executable == "adb-observability-test")
            #expect(logCommand?.outputLimitBytes == LogBackfillLimits.maximumAggregateRawBytes)
            #expect(commands.map(\.arguments).contains(clockArguments))
        }
    }

    @Test("Application backfill resolves a positive PID and never widens scope")
    func readsApplicationBackfill() async throws {
        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example_app.release",
        ]
        let logArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "logcat", "-d", "-v", "threadtime", "--pid=4321", "-t", "970.500",
        ]
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(pidArguments): [.output("4321 9999\n")],
            observabilityCommandKey(Self.clockArguments): [.output("1000.500\n")],
            observabilityCommandKey(logArguments): [
                .output("01-02 03:04:05.678  4321  7 D App: scoped\n"),
            ],
        ]) { fixture in
            let payload = try await fixture.provider.readLogBackfill(
                LogBackfillRequest(
                    scope: .application,
                    applicationID: "com.example_app.release",
                ),
                for: fixture.context,
            )

            #expect(payload.entries.first?.message == "scoped")
            #expect(payload.entries.first?.processID == 4321)
            let commands = await fixture.executor.commands.map(\.arguments)
            let domainCommands = commands.filter {
                [pidArguments, Self.clockArguments, logArguments].contains($0)
            }
            #expect(domainCommands == [pidArguments, Self.clockArguments, logArguments])
        }
    }

    @Test("A boot swap after logcat completes prevents finite result publication")
    func rejectsBootSwapBeforeBackfillPublication() async throws {
        let logArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "logcat", "-d", "-v", "threadtime", "-t", "970.500",
        ]
        let changedBoot = "ffffffff-eeee-4ddd-8ccc-bbbbbbbbbbbb"
        try await withAndroidObservabilityFixture(
            domainResponses: [
                observabilityCommandKey(Self.clockArguments): [.output("1000.500\n")],
                observabilityCommandKey(logArguments): [
                    .output("01-02 03:04:05.678  123  7 I App: stale\n"),
                ],
            ],
            observedBootIdentities: [AndroidObservabilityFixture.bootIdentity, changedBoot],
        ) { fixture in

            do {
                _ = try await fixture.provider.readLogBackfill(
                    LogBackfillRequest(scope: .device),
                    for: fixture.context,
                )
                Issue.record("Expected device_changed before log publication")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
                #expect(error.details.contains(.init(key: "actualBootIdentity", value: changedBoot)))
            }
            #expect(await fixture.executor.commands.contains { $0.arguments == logArguments })
        }
    }

    #if !os(Windows)
        @Test(
            "Provider follow maps a finite native source and completes cleanly",
            .timeLimit(.minutes(1)),
        )
        func followsNativeSourceToCompletion() async throws {
            try await withAndroidObservabilityFixture(
                domainResponses: [:],
                adbExecutablePath: "/bin/echo",
            ) { fixture in
                let subscription = try await fixture.provider.followLogs(
                    LogFollowRequest(scope: .device),
                    for: fixture.context,
                )
                try await closingOnExit({ await subscription.close() }) {
                    var iterator = subscription.events.makeAsyncIterator()

                    if case let .some(.entry(entry)) = try await iterator.next() {
                        #expect(entry.message.contains("logcat"))
                    } else {
                        Issue.record("Expected echo output to be preserved as one log entry")
                    }
                    #expect(try await iterator.next() == nil)
                }
            }
        }

        @Test(
            "Application follow resolves a positive PID and starts only PID-scoped logcat",
            .timeLimit(.minutes(1)),
        )
        func followsApplicationLogsWithPIDScope() async throws {
            let pidArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "pidof", "com.example.follow",
            ]
            try await withAndroidObservabilityFixture(
                domainResponses: [
                    observabilityCommandKey(pidArguments): [.output("4321 9999\n")],
                ],
                adbExecutablePath: "/bin/echo",
            ) { fixture in
                let subscription = try await fixture.provider.followLogs(
                    LogFollowRequest(
                        scope: .application,
                        applicationID: "com.example.follow",
                    ),
                    for: fixture.context,
                )
                try await closingOnExit({ await subscription.close() }) {
                    var iterator = subscription.events.makeAsyncIterator()

                    if case let .some(.entry(entry)) = try await iterator.next() {
                        #expect(entry.message.contains("logcat"))
                        #expect(entry.message.contains("--pid=4321"))
                        #expect(!entry.message.contains("--pid=9999"))
                    } else {
                        Issue.record("Expected the PID-scoped echo command as a log entry")
                    }
                    #expect(try await iterator.next() == nil)

                    let commands = await fixture.executor.commands.map(\.arguments)
                    #expect(commands.filter { $0 == pidArguments } == [pidArguments])
                }
            }
        }

        @Test(
            "Before API 31 logcat has no --uid: the follow stays on the pid",
            .timeLimit(.minutes(1)),
        )
        func followsApplicationLogsByPIDBeforeAPI31() async throws {
            let pidArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "pidof", "com.example.follow",
            ]
            let sdkArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "getprop", "ro.build.version.sdk",
            ]
            try await withAndroidObservabilityFixture(
                domainResponses: [
                    observabilityCommandKey(pidArguments): [.output("4321\n")],
                    observabilityCommandKey(sdkArguments): [.output("30\n")],
                ],
                adbExecutablePath: "/bin/echo",
            ) { fixture in
                let subscription = try await fixture.provider.followLogs(
                    LogFollowRequest(scope: .application, applicationID: "com.example.follow"),
                    for: fixture.context,
                )
                try await closingOnExit({ await subscription.close() }) {
                    var iterator = subscription.events.makeAsyncIterator()
                    if case let .some(.entry(entry)) = try await iterator.next() {
                        #expect(entry.message.contains("--pid=4321"))
                        #expect(!entry.message.contains("--uid="))
                    } else {
                        Issue.record("Expected the pid-scoped echo command as a log entry")
                    }
                    #expect(try await iterator.next() == nil)
                }
            }
        }

        @Test(
            "Application follow follows the app's uid, so a relaunched app stays followed",
            .timeLimit(.minutes(1)),
        )
        func followsApplicationLogsByUID() async throws {
            let pidArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "pidof", "com.example.follow",
            ]
            let uidArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "stat", "-c", "%u", "/proc/4321",
            ]
            let sdkArguments = [
                "-s", AndroidObservabilityFixture.serial,
                "shell", "getprop", "ro.build.version.sdk",
            ]
            try await withAndroidObservabilityFixture(
                domainResponses: [
                    observabilityCommandKey(pidArguments): [.output("4321\n")],
                    observabilityCommandKey(sdkArguments): [.output("34\n")],
                    observabilityCommandKey(uidArguments): [.output("10123\n")],
                ],
                adbExecutablePath: "/bin/echo",
            ) { fixture in
                let subscription = try await fixture.provider.followLogs(
                    LogFollowRequest(scope: .application, applicationID: "com.example.follow"),
                    for: fixture.context,
                )
                try await closingOnExit({ await subscription.close() }) {
                    var iterator = subscription.events.makeAsyncIterator()
                    if case let .some(.entry(entry)) = try await iterator.next() {
                        #expect(entry.message.contains("--uid=10123"))
                        #expect(!entry.message.contains("--pid="))
                    } else {
                        Issue.record("Expected the uid-scoped echo command as a log entry")
                    }
                    #expect(try await iterator.next() == nil)
                }
            }
        }

        @Test(
            "Provider follow cancellation closes and reaps a live native source",
            .timeLimit(.minutes(1)),
        )
        func cancelsLiveNativeFollow() async throws {
            // `yes` with a fixed line: GNU `yes` refuses adb's `-s` option and exits at once.
            let writer = FileManager.default.temporaryDirectory
                .appendingPathComponent("trail-endless-logcat-\(UUID().uuidString)")
            try Data("#!/bin/sh\nexec yes 'I/Trail: line'\n".utf8).write(to: writer)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: writer.path)
            defer { try? FileManager.default.removeItem(at: writer) }
            try await withAndroidObservabilityFixture(
                domainResponses: [:],
                adbExecutablePath: writer.path,
            ) { fixture in
                let subscription = try await fixture.provider.followLogs(
                    LogFollowRequest(scope: .device),
                    for: fixture.context,
                )
                try await closingOnExit({ await subscription.close() }) {
                    var iterator = subscription.events.makeAsyncIterator()
                    let first = try await iterator.next()
                    #expect(first != nil)

                    async let firstClose: Void = subscription.close()
                    async let secondClose: Void = subscription.close()
                    _ = await (firstClose, secondClose)
                }
            }
        }
    #endif

    @Test("A stopped application returns typed absence without issuing unscoped logcat")
    func stoppedApplicationDoesNotWidenScope() async throws {
        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example.Stopped",
        ]
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(pidArguments): [.output("", exitCode: 1)],
        ]) { fixture in
            do {
                _ = try await fixture.provider.readLogBackfill(
                    LogBackfillRequest(
                        scope: .application,
                        applicationID: "com.example.Stopped",
                    ),
                    for: fixture.context,
                )
                Issue.record("Expected application_not_running")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotRunning)
                #expect(error.retryable)
                #expect(error.details.contains(
                    .init(key: "applicationId", value: "com.example.Stopped"),
                ))
            }
            let commands = await fixture.executor.commands
            #expect(!commands.contains { $0.arguments.contains("logcat") })
        }
    }

    @Test("Application follow refuses a stopped app before starting unscoped logcat")
    func stoppedApplicationFollowDoesNotWidenScope() async throws {
        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example.StoppedFollow",
        ]
        try await withAndroidObservabilityFixture(
            domainResponses: [
                observabilityCommandKey(pidArguments): [.output("", exitCode: 1)],
            ],
            adbExecutablePath: "/must-not-start-unscoped-logcat",
        ) { fixture in

            do {
                _ = try await fixture.provider.followLogs(
                    LogFollowRequest(
                        scope: .application,
                        applicationID: "com.example.StoppedFollow",
                    ),
                    for: fixture.context,
                )
                Issue.record("Expected application_not_running")
            } catch let error as TrailError {
                #expect(error.code == .applicationNotRunning)
                #expect(error.retryable)
                #expect(error.details.contains(
                    .init(key: "applicationId", value: "com.example.StoppedFollow"),
                ))
            }

            let commands = await fixture.executor.commands.map(\.arguments)
            #expect(commands.filter { $0 == pidArguments } == [pidArguments])
            #expect(!commands.contains { $0.contains("logcat") })
        }
    }

    @Test("Application follow preserves PID lookup cancellation and never starts logcat")
    func applicationFollowPreservesPIDLookupCancellation() async throws {
        let pidArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "shell", "pidof", "com.example.CancelledFollow",
        ]
        try await withAndroidObservabilityFixture(
            domainResponses: [
                observabilityCommandKey(pidArguments): [.cancellation],
            ],
            adbExecutablePath: "/must-not-start-after-cancellation",
        ) { fixture in

            do {
                _ = try await fixture.provider.followLogs(
                    LogFollowRequest(
                        scope: .application,
                        applicationID: "com.example.CancelledFollow",
                    ),
                    for: fixture.context,
                )
                Issue.record("Expected CancellationError")
            } catch is CancellationError {
                // Cancellation is control flow and must not be normalized into a provider failure.
            } catch {
                Issue.record("Expected CancellationError, got \(String(reflecting: type(of: error)))")
            }

            let commands = await fixture.executor.commands.map(\.arguments)
            #expect(commands.filter { $0 == pidArguments } == [pidArguments])
            #expect(!commands.contains { $0.contains("logcat") })
        }
    }

    @Test("A native failure is typed and does not expose stdout or stderr")
    func sanitizesNativeFailure() async throws {
        let logArguments = [
            "-s", AndroidObservabilityFixture.serial,
            "logcat", "-d", "-v", "threadtime", "-t", "970.500",
        ]
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(Self.clockArguments): [.output("1000.500\n")],
            observabilityCommandKey(logArguments): [
                .output(
                    "must-not-escape",
                    standardError: "private /Users/example",
                    exitCode: 1,
                ),
            ],
        ]) { fixture in
            do {
                _ = try await fixture.provider.readLogBackfill(
                    LogBackfillRequest(scope: .device),
                    for: fixture.context,
                )
                Issue.record("Expected host transport failure")
            } catch let error as TrailError {
                #expect(error.code == .hostTransportUnavailable)
                #expect(error.retryable)
                #expect(!error.message.contains("private"))
                #expect(!error.details.contains { $0.value.contains("/Users/example") })
            }
        }
    }

    @Test("An unsupported guest clock returns typed unavailability without pretending a window")
    func rejectsUnrepresentableLookback() async throws {
        try await withAndroidObservabilityFixture(domainResponses: [
            observabilityCommandKey(Self.clockArguments): [.output("unsupported\n")],
        ]) { fixture in
            do {
                _ = try await fixture.provider.readLogBackfill(
                    LogBackfillRequest(scope: .device, lookbackSeconds: 30),
                    for: fixture.context,
                )
                Issue.record("Expected capability_unavailable")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(!error.retryable)
                #expect(error.details.contains(.init(key: "lookbackSeconds", value: "30")))
                #expect(!error.message.contains("unsupported"))
            }
            let commands = await fixture.executor.commands
            #expect(!commands.contains { $0.arguments.contains("logcat") })
        }
    }

    @Test("Capability discovery advertises observability only when ADB tooling resolved")
    func capabilityTruthfulness() {
        let unavailable = AndroidEmulatorToolsProvider(
            environment: .init(variables: [:]),
        ).observabilityCapabilities
        #expect(unavailable.map(\.id) == [.logs, .performance])
        #expect(unavailable.allSatisfy { $0.status == .unavailable })
        #expect(unavailable.allSatisfy { $0.diagnostic != nil })
        #expect(unavailable.flatMap(\.operations).allSatisfy { $0.diagnostic != nil })
    }

    private static let clockArguments = [
        "-s", AndroidObservabilityFixture.serial,
        "shell", "date", "+%s.%3N",
    ]
}
