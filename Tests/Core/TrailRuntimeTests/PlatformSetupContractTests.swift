import Foundation
import Testing
@testable import TrailRuntime

@Suite("Platform setup contract")
struct PlatformSetupContractTests {
    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(T.self, from: encoder.encode(value))
    }

    private static let date = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("A full snapshot survives a Codable round trip")
    func snapshotRoundTrip() throws {
        let job = PlatformSetupJobState(
            id: "01J0000000000000000000000A",
            platform: .iOS,
            steps: [.download, .install, .createDevice],
            phase: .downloading,
            outcome: .failed(.network),
            bytesDone: 3_200_000_000,
            bytesTotal: 8_321_588_736,
            bytesPerSecond: 12_500_000.5,
            consecutiveFailures: 2,
            startedAt: Self.date,
            updatedAt: Self.date,
            stepIndex: 1,
            resumable: true,
            bytesResumedFrom: 1_000_000
        )
        let entry = PlatformSetupEntry(
            platform: .iOS,
            status: .needsAction,
            reason: .runtimeMissing,
            toolchain: PlatformToolchainFact(name: "Xcode", version: "27.2", path: "/Applications/Xcode.app"),
            system: PlatformSystemFact(name: "iOS", version: "27.2", build: "24B114", installed: false),
            device: PlatformDeviceFact(name: "iPhone 18 Pro", modelID: "id", exists: false),
            plan: [
                PlatformSetupStep(
                    kind: .download,
                    downloadBytes: 8_321_588_736,
                    peakDiskBytes: 18_643_177_472,
                    blockedBy: .insufficientDisk(needBytes: 18_643_177_472, freeBytes: 14_000_000_000)
                ),
                PlatformSetupStep(kind: .createDevice, blockedBy: .toolchain(reason: .xcodeUnsupported)),
                PlatformSetupStep(kind: .install, blockedBy: .deviceInUse(deviceID: "emulator-5554"), component: "platform-tools"),
            ],
            job: job,
            licenses: [
                PlatformSetupLicense(id: "android-sdk-license", accepted: false),
                PlatformSetupLicense(id: "other", accepted: true),
            ]
        )
        let snapshot = PlatformSetupSnapshot(
            platforms: [entry],
            disk: HostDiskSpace(freeBytes: 14_000_000_000, volume: "/")
        )
        #expect(try roundTrip(snapshot) == snapshot)
    }

    @Test("Every outcome round trips")
    func outcomes() throws {
        var outcomes: [PlatformSetupOutcome] = [.succeeded, .cancelled, .interrupted]
        for failureClass in PlatformSetupFailureClass.allCases {
            outcomes.append(.failed(failureClass))
        }
        for outcome in outcomes {
            #expect(try roundTrip(outcome) == outcome)
        }
    }

    @Test("Raw values are stable snake_case codes")
    func rawValues() {
        #expect(PlatformSetupReason.allCases.map(\.rawValue) == [
            "xcode_not_installed", "xcode_unsupported", "xcode_needs_first_launch",
            "macos_unsupported", "runtime_missing", "device_missing", "tools_missing", "tools_outdated",
        ])
        #expect(PlatformSetupFailureClass.integrity.rawValue == "integrity")
        #expect(PlatformSetupStepKind.allCases.map(\.rawValue) == ["download", "install", "create_device"])
        #expect(PlatformSetupPhase.waitingNetwork.rawValue == "waiting_network")
        #expect(PlatformSetupStatus.needsAction.rawValue == "needs_action")
    }

    @Test("New fields default to the iOS behaviour")
    func defaults() {
        let job = PlatformSetupJobState(
            id: "j", platform: .iOS, steps: [.download], phase: .preparing, startedAt: Self.date, updatedAt: Self.date
        )
        #expect(job.stepIndex == nil && job.resumable == false && job.bytesResumedFrom == nil)
        #expect(PlatformSetupEntry(platform: .iOS, status: .ready).licenses.isEmpty)
        #expect(PlatformSetupStep(kind: .download).component == nil)
        let input = PlatformSetupRunInput()
        #expect(input.acceptedLicenses.isEmpty && input.systemVersion == nil && input.component == nil)
        #expect(PlatformSetupProgress(phase: .downloading).resumedFromBytes == nil)
        #expect(TrailErrorCode.licenseRequired.rawValue == "license_required")
    }
}
