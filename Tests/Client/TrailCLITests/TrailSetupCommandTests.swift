import ArgumentParser
import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

private let disk = TrailPlatformSetupDisk(freeBytes: 120_000_000_000, volume: "Macintosh HD")

private func entry(
    status: TrailPlatformSetupStatus,
    reason: TrailPlatformSetupReason? = nil,
    plan: [TrailPlatformSetupStep] = [],
    job: TrailPlatformSetupJob? = nil,
    system: TrailPlatformSystem? = TrailPlatformSystem(name: "iOS", version: "27.2", installed: false),
    device: TrailPlatformSetupDevice? = TrailPlatformSetupDevice(name: "iPhone 18 Pro", exists: false),
    toolchain: TrailPlatformToolchain? = TrailPlatformToolchain(name: "Xcode", version: "27.2")
) -> TrailPlatformSetupEntry {
    TrailPlatformSetupEntry(
        platform: .ios,
        status: status,
        reason: reason,
        toolchain: toolchain,
        system: system,
        device: device,
        plan: plan,
        job: job
    )
}

private func job(
    phase: TrailPlatformSetupPhase = .downloading,
    outcome: TrailPlatformSetupOutcome? = nil,
    done: Int64? = nil,
    total: Int64? = nil,
    rate: Double? = nil,
    failures: Int = 0,
    id: String = "job-1"
) -> TrailPlatformSetupJob {
    TrailPlatformSetupJob(
        id: id,
        platform: .ios,
        steps: [.download, .install, .createDevice],
        phase: phase,
        outcome: outcome,
        bytesDone: done,
        bytesTotal: total,
        bytesPerSecond: rate,
        consecutiveFailures: failures,
        startedAt: Date(timeIntervalSince1970: 0),
        updatedAt: Date(timeIntervalSince1970: 1)
    )
}

private let downloadPlan = [
    TrailPlatformSetupStep(kind: .download, downloadBytes: 8_300_000_000, peakDiskBytes: 12_000_000_000),
    TrailPlatformSetupStep(kind: .install),
    TrailPlatformSetupStep(kind: .createDevice),
]

@Suite("trail setup text")
struct TrailSetupTextTests {
    @Test("every state of the table reads as the spec says")
    func stateTable() {
        func text(_ entry: TrailPlatformSetupEntry, _ disk: TrailPlatformSetupDisk = disk) -> String {
            SetupText.state(of: entry, disk: disk)
        }
        #expect(text(entry(status: .checking)) == "Checking…")
        #expect(
            text(entry(
                status: .ready,
                system: TrailPlatformSystem(name: "iOS", version: "27.2", installed: true),
                device: TrailPlatformSetupDevice(name: "iPhone 18 Pro", exists: true)
            )) == "Xcode 27.2 · iPhone 18 Pro, iOS 27.2"
        )
        #expect(text(entry(status: .needsAction, reason: .xcodeNotInstalled, toolchain: nil)) == "Needs Xcode from the App Store.")
        #expect(
            text(entry(
                status: .unsupported,
                reason: .xcodeUnsupported,
                toolchain: TrailPlatformToolchain(name: "Xcode", version: "26.4")
            )) == "Xcode 26.4 found. Trail needs Xcode 27."
        )
        #expect(text(entry(status: .needsAction, reason: .xcodeNeedsFirstLaunch)) == "Xcode 27.2 needs to finish its setup.")
        #expect(
            text(entry(status: .needsAction, reason: .runtimeMissing, plan: downloadPlan))
                == "Xcode 27.2 · iOS 27.2 Simulator not installed"
        )
        #expect(
            text(entry(
                status: .needsAction,
                reason: .runtimeMissing,
                plan: [TrailPlatformSetupStep(
                    kind: .download,
                    downloadBytes: 8_300_000_000,
                    peakDiskBytes: 12_000_000_000,
                    blockedBy: .insufficientDisk(needBytes: 12_000_000_000, freeBytes: 9_000_000_000)
                )]
            )) == "Needs 12 GB free during install. 9 GB free."
        )
        #expect(
            text(entry(status: .needsAction, reason: .deviceMissing)) == "iOS 27.2 · Creates an iPhone 18 Pro"
        )
    }

    @Test("a running job reads by phase; ETA only with a steady rate")
    func jobPhases() {
        func text(_ job: TrailPlatformSetupJob) -> String {
            SetupText.state(of: entry(status: .needsAction, reason: .runtimeMissing, job: job), disk: disk)
        }
        #expect(text(job(phase: .preparing)) == "Contacting Apple…")
        #expect(text(job(done: 3_200_000_000, total: 8_300_000_000)) == "3.2 of 8.3 GB · Estimating…")
        #expect(
            text(job(done: 3_200_000_000, total: 8_300_000_000, rate: 14_000_000)) == "3.2 of 8.3 GB · 6 min"
        )
        #expect(text(job(phase: .waitingNetwork)) == "Waiting for network.")
        #expect(text(job(phase: .stalled)) == "Taking longer than usual.")
        #expect(text(job(phase: .installing)) == "Installing…")
        #expect(text(job(phase: .creating)) == "Creating iPhone 18 Pro…")
        #expect(text(job(phase: .cancelling)) == "Cancelling…")
    }

    @Test("failures say the class; the second one in a row adds the Xcode way")
    func failures() {
        func text(_ failure: TrailPlatformSetupFailureClass, failures: Int = 1) -> String {
            SetupText.state(
                of: entry(
                    status: .needsAction,
                    reason: .runtimeMissing,
                    job: job(outcome: .failed(failure), failures: failures)
                ),
                disk: disk
            )
        }
        #expect(text(.network) == "The download stopped: the connection dropped.")
        #expect(text(.server) == "Apple's server returned an error.")
        #expect(text(.timeout) == "Apple's server didn't respond.")
        #expect(text(.disk) == "Not enough space to install.")
        #expect(
            text(.network, failures: 2)
                == "The download stopped: the connection dropped. You can also get it in Xcode › Settings › Components."
        )
        #expect(
            SetupText.state(
                of: entry(status: .needsAction, reason: .runtimeMissing, job: job(outcome: .interrupted)),
                disk: disk
            ) == "Stopped when Trail quit. Starts over."
        )
    }

    @Test("the snapshot prints one line per platform and the free disk")
    func snapshotLines() {
        let lines = SetupText.lines(for: TrailPlatformSetupSnapshot(
            platforms: [entry(status: .needsAction, reason: .runtimeMissing, plan: downloadPlan)],
            disk: disk
        ))
        #expect(lines.count == 2)
        #expect(lines[0].hasPrefix("iOS     "))
        #expect(lines[0].contains("8.3 GB download, needs 12 GB free at peak"))
        #expect(lines[1] == "Free disk space: 120 GB on Macintosh HD")
    }

    @Test("the snapshot lists each component with its version and path, from the same document")
    func componentLines() {
        let android = TrailPlatformSetupEntry(
            platform: .android, status: .needsAction, reason: .toolsMissing,
            components: [
                TrailPlatformComponent(id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"),
                TrailPlatformComponent(id: "emulator", installed: false),
            ]
        )
        let lines = SetupText.lines(for: TrailPlatformSetupSnapshot(platforms: [android], disk: disk))
        #expect(lines.contains("Android platform-tools  37.0.1 · /opt/homebrew/bin/adb"))
        #expect(lines.contains("Android emulator  not installed"))
        #expect(lines.last == "Free disk space: 120 GB on Macintosh HD")
        let bare = TrailPlatformSetupEntry(
            platform: .ios, status: .ready,
            components: [TrailPlatformComponent(id: "runtime", installed: true)]
        )
        #expect(SetupText.componentLines(for: bare) == ["iOS runtime  installed"])
    }

    @Test("sizes read in decimal units")
    func sizes() {
        #expect(SetupText.bytes(8_300_000_000) == "8.3 GB")
        #expect(SetupText.bytes(9_000_000_000) == "9 GB")
        #expect(SetupText.bytes(12_400_000_000) == "12 GB")
        #expect(SetupText.bytes(512_000_000) == "512 MB")
    }
}

@Suite("trail setup command")
struct TrailSetupCommandTests {
    private final class Recorder: Sendable {
        let output = Mutex("")
        let errors = Mutex("")
        let starts = Mutex<[String]>([])
        let cancels = Mutex<[DevicePlatform]>([])
    }

    private func environment(
        _ recorder: Recorder,
        snapshot: TrailPlatformSetupSnapshot
    ) -> TrailCommandEnvironment {
        TrailCommandEnvironment(
            daemonStatus: { .stopped },
            ensureDaemon: { throw failure() },
            shutdownDaemon: { throw failure() },
            devices: { throw failure() },
            sessions: { throw failure() },
            probeSession: { _ in throw failure() },
            platformSetup: { snapshot },
            startPlatformSetup: { platform, confirm, build, model, licenses, systemVersion, _, components in
                // As the daemon decides: licenses first, then confirmation.
                let pending = snapshot.platforms.first { $0.platform == platform }?.licenses
                    .filter { !$0.accepted && !licenses.contains($0.id) }.map(\.id) ?? []
                if !pending.isEmpty {
                    throw TrailClientError(
                        code: .licenseRequired,
                        message: "Licenses must be accepted.",
                        details: [.init(key: "licenses", value: pending.joined(separator: ","))]
                    )
                }
                guard confirm else {
                    throw TrailClientError(
                        code: .confirmationRequired,
                        message: "Confirmation is required.",
                        details: [
                            .init(key: "effect", value: "platform.setup"),
                            .init(key: "summary", value: "Setting up iOS downloads 8.3 GB and needs 12 GB free while installing."),
                        ]
                    )
                }
                recorder.starts.withLock {
                    $0.append("\(platform.rawValue) \(build ?? "-") \(model ?? "-") \(licenses.joined(separator: ",")) \(systemVersion ?? "-") \(components.joined(separator: ","))")
                }
                return job()
            },
            platformSetupLicense: { _, id in TrailPlatformSetupLicenseText(id: id, text: "License \(id) text") },
            cancelPlatformSetup: { platform in
                recorder.cancels.withLock { $0.append(platform) }
                return job(phase: .cancelling)
            },
            detectPlatformSetup: { snapshot },
            openSessionHold: { _ in throw failure() },
            currentDirectory: URL(fileURLWithPath: "/Users/me/work", isDirectory: true),
            waitForInterrupt: {},
            writeStandardOutput: { value in recorder.output.withLock { $0 += value } },
            writeStandardError: { value in recorder.errors.withLock { $0 += value } }
        )
    }

    private let missing = TrailPlatformSetupSnapshot(
        platforms: [entry(status: .needsAction, reason: .runtimeMissing, plan: downloadPlan)],
        disk: disk
    )

    @Test("setup with no subcommand prints the state; --json prints the snapshot")
    func status() async throws {
        let recorder = Recorder()
        let environment = environment(recorder, snapshot: missing)
        try await TrailCommand.execute(arguments: ["setup"], environment: environment)
        #expect(recorder.output.withLock { $0 }.contains("iOS"))
        #expect(recorder.output.withLock { $0 }.contains("Free disk space"))

        let jsonRecorder = Recorder()
        try await TrailCommand.execute(
            arguments: ["setup", "--json"],
            environment: self.environment(jsonRecorder, snapshot: missing)
        )
        let text = jsonRecorder.output.withLock { $0 }
        #expect(text.contains("\"command\":\"setup.status\"") || text.contains("\"command\" : \"setup.status\""))
        #expect(text.contains("runtime_missing"))
    }

    @Test("start without --confirm prints the plan, exits non-zero and starts nothing")
    func startNeedsConfirm() async throws {
        let recorder = Recorder()
        let environment = environment(recorder, snapshot: missing)
        await #expect(throws: ExitCode.self) {
            try await TrailCommand.execute(arguments: ["setup", "start", "ios"], environment: environment)
        }
        #expect(recorder.starts.withLock { $0 }.isEmpty)
        let errors = recorder.errors.withLock { $0 }
        #expect(errors.contains("confirmation"))
        #expect(errors.contains("8.3 GB"))
        #expect(errors.contains("--confirm"))
    }

    @Test("start --confirm --detach starts one job with the build and model and returns")
    func startDetached() async throws {
        let recorder = Recorder()
        let environment = environment(recorder, snapshot: missing)
        try await TrailCommand.execute(
            arguments: [
                "setup", "start", "ios", "--confirm", "--detach",
                "--build", "24A100", "--model", "com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro",
                "--accept-license", "a", "--accept-license", "b", "--system-version", "36",
            ],
            environment: environment
        )
        #expect(recorder.starts.withLock { $0 } == ["ios 24A100 com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro a,b 36 "])
        #expect(recorder.output.withLock { $0 }.contains("trail setup cancel ios"))
    }

    @Test("start --component platform-tools passes the repeatable option as the component list")
    func startComponent() async throws {
        let recorder = Recorder()
        try await TrailCommand.execute(
            arguments: ["setup", "start", "android", "--confirm", "--detach", "--component", "platform-tools"],
            environment: environment(recorder, snapshot: missing)
        )
        #expect(recorder.starts.withLock { $0 } == ["android - -  - platform-tools"])
    }

    @Test("cancel asks the daemon to cancel the platform")
    func cancel() async throws {
        let recorder = Recorder()
        try await TrailCommand.execute(
            arguments: ["setup", "cancel", "ios"],
            environment: environment(recorder, snapshot: missing)
        )
        #expect(recorder.cancels.withLock { $0 } == [.ios])
        #expect(recorder.output.withLock { $0 }.contains("Cancelling"))
    }

    @Test("a pending license stops start until it is accepted by id")
    func licenseRequired() async throws {
        let recorder = Recorder()
        let withLicense = TrailPlatformSetupSnapshot(
            platforms: [TrailPlatformSetupEntry(
                platform: .android, status: .needsAction, reason: .toolsMissing, plan: downloadPlan,
                licenses: [TrailPlatformSetupLicense(id: "android-sdk-license", accepted: false)]
            )],
            disk: disk
        )
        let environment = environment(recorder, snapshot: withLicense)
        await #expect(throws: ExitCode.self) {
            try await TrailCommand.execute(arguments: ["setup", "start", "android", "--confirm", "--detach"], environment: environment)
        }
        #expect(recorder.starts.withLock { $0 }.isEmpty)
        #expect(recorder.errors.withLock { $0 }.contains("--accept-license"))
        try await TrailCommand.execute(
            arguments: ["setup", "start", "android", "--confirm", "--detach", "--accept-license", "android-sdk-license"],
            environment: environment
        )
        #expect(recorder.starts.withLock { $0 }.count == 1)
        try await TrailCommand.execute(arguments: ["setup", "license", "android", "x"], environment: environment)
        #expect(recorder.output.withLock { $0 }.contains("License x text"))
    }

    @Test("an unknown platform is refused by the parser")
    func unknownPlatform() async {
        let recorder = Recorder()
        let environment = environment(recorder, snapshot: missing)
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(arguments: ["setup", "start", "windows", "--confirm"], environment: environment)
        }
        #expect(recorder.starts.withLock { $0 }.isEmpty)
    }
}

@Suite("trail setup follow")
struct TrailSetupFollowTests {
    private func snapshot(_ job: TrailPlatformSetupJob?) -> TrailPlatformSetupSnapshot {
        TrailPlatformSetupSnapshot(
            platforms: [entry(status: .needsAction, reason: .runtimeMissing, plan: downloadPlan, job: job)],
            disk: disk
        )
    }

    @Test("progress comes from the observation until the job succeeds")
    func followsToSuccess() async throws {
        let stream = AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> { continuation in
            continuation.yield(.value(snapshot(job(phase: .preparing)), revision: 1))
            continuation.yield(.value(
                snapshot(job(done: 1_000_000_000, total: 8_300_000_000, rate: 10_000_000)),
                revision: 2
            ))
            continuation.yield(.value(snapshot(job(phase: .installing)), revision: 3))
            continuation.yield(.value(snapshot(job(phase: .creating, outcome: .succeeded)), revision: 4))
            continuation.finish()
        }
        let seen = Mutex<[String]>([])
        let result = try await followSetupJob(
            jobID: "job-1",
            platform: .ios,
            stream: stream,
            waitForInterrupt: { try? await Task.sleep(for: .seconds(3600)) },
            onProgress: { text in seen.withLock { $0.append(text) } }
        )
        guard case let .finished(finished) = result else {
            Issue.record("expected finished, got \(result)")
            return
        }
        #expect(finished.outcome == .succeeded)
        #expect(seen.withLock { $0 } == ["Contacting Apple…", "1 of 8.3 GB · 12 min", "Installing…"])
    }

    @Test("a failed job ends the follow with the failure")
    func followsToFailure() async throws {
        let stream = AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> { continuation in
            continuation.yield(.value(snapshot(job(outcome: .failed(.network))), revision: 1))
            continuation.finish()
        }
        let result = try await followSetupJob(
            jobID: "job-1",
            platform: .ios,
            stream: stream,
            waitForInterrupt: { try? await Task.sleep(for: .seconds(3600)) },
            onProgress: { _ in }
        )
        guard case let .finished(finished) = result else {
            Issue.record("expected finished, got \(result)")
            return
        }
        let error = setupFailure(finished, platform: .ios)
        #expect(error.message == "The download stopped: the connection dropped.")
        #expect(error.retryable)
    }

    @Test("Ctrl-C detaches while the job goes on")
    func detaches() async throws {
        let stream = AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> { continuation in
            continuation.yield(.value(snapshot(job(phase: .preparing)), revision: 1))
            // Never finishes: the job runs.
        }
        let result = try await followSetupJob(
            jobID: "job-1",
            platform: .ios,
            stream: stream,
            waitForInterrupt: {},
            onProgress: { _ in }
        )
        #expect(result == .detached)
    }

    @Test("a snapshot without the job and a ready platform ends the follow as success")
    func clearedReady() async throws {
        let ready = TrailPlatformSetupSnapshot(
            platforms: [entry(status: .ready, reason: nil, plan: [], job: nil)],
            disk: disk
        )
        let stream = AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> { continuation in
            continuation.yield(.value(ready, revision: 1))
            continuation.finish()
        }
        let result = try await followSetupJob(
            jobID: "job-1",
            platform: .ios,
            stream: stream,
            waitForInterrupt: { try? await Task.sleep(for: .seconds(3600)) },
            onProgress: { _ in }
        )
        #expect(result == .clearedReady)
    }

    @Test("a snapshot without the job ends the follow as lost")
    func lostJob() async throws {
        let stream = AsyncThrowingStream<TrailObserved<TrailPlatformSetupSnapshot>, any Error> { continuation in
            continuation.yield(.value(snapshot(nil), revision: 1))
            continuation.finish()
        }
        let result = try await followSetupJob(
            jobID: "job-1",
            platform: .ios,
            stream: stream,
            waitForInterrupt: { try? await Task.sleep(for: .seconds(3600)) },
            onProgress: { _ in }
        )
        #expect(result == .lost)
    }
}

private func failure() -> TrailClientError {
    TrailClientError(code: .internal, message: "unexpected call")
}
