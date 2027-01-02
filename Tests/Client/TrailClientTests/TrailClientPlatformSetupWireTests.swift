import Foundation
import Testing
import TrailAPITypes

@testable import TrailClient

/// The client side of platform setup: the wire document maps to the public model, every enum
/// value the client declares exists in the contract, and a value the client does not know is a
/// protocol mismatch, never a guess.
@Suite("Platform setup client wire")
struct TrailClientPlatformSetupWireTests {
    private static func document(
        reason: String = "runtime_missing",
        outcome: String? = nil,
        failureClass: String? = nil,
        phase: String = "downloading",
        blockKind: String = "insufficient_disk",
        extras: Bool = false
    ) -> Data {
        var job = """
        "id": "job-1", "platform": "ios", "steps": ["download", "install", "create_device"],
        "phase": "\(phase)", "bytesDone": 5, "bytesTotal": 10, "bytesPerSecond": 2.5,
        "consecutiveFailures": 1, "startedAtMilliseconds": 1800000000250, "updatedAtMilliseconds": 1800000060500
        """
        if let outcome { job += ", \"outcome\": \"\(outcome)\"" }
        if let failureClass { job += ", \"failureClass\": \"\(failureClass)\"" }
        if extras { job += ", \"stepIndex\": 1, \"resumable\": true, \"bytesResumedFrom\": 4, \"component\": \"app-instance\"" }
        let licenses = extras
            ? ", \"licenses\": [{\"id\": \"android-sdk-license\", \"accepted\": false}]"
                + ", \"components\": [{\"id\": \"platform-tools\", \"installed\": true, \"version\": \"37.0.1\","
                + " \"path\": \"/opt/homebrew/bin/adb\"}, {\"id\": \"emulator\", \"installed\": false}]"
            : ""
        let component = extras ? ", \"component\": \"platform-tools\"" : ""
        return Data("""
        {
          "platforms": [{
            "platform": "ios", "status": "needs_action", "reason": "\(reason)",
            "toolchain": {"name": "Xcode", "version": "27.2", "path": "/Applications/Xcode.app"},
            "system": {"name": "iOS", "version": "27.2", "build": "24B114", "installed": false},
            "device": {"name": "iPhone 18 Pro", "modelId": "type", "exists": false},
            "plan": [
              {"kind": "download", "downloadBytes": 9, "peakDiskBytes": 12,
               "blockedBy": {"kind": "\(blockKind)", "needBytes": 12, "freeBytes": 9, "reason": "xcode_unsupported", "deviceId": "emulator-5554"}\(component)},
              {"kind": "create_device"}
            ],
            "job": {\(job)}\(licenses)
          }],
          "disk": {"freeBytes": 9, "volume": "/"},
          "metadata": {"protocolVersion": {"major": 0, "minor": 1}, "correlationId": "c"}
        }
        """.utf8)
    }

    private static func map(_ data: Data) throws -> TrailPlatformSetupSnapshot {
        try PlatformSetupWireMapper.snapshot(
            JSONDecoder().decode(Components.Schemas.PlatformSetupResponse.self, from: data)
        )
    }

    @Test("The optional engine reports its available release separately from the installed version")
    func mapsEngineDistribution() throws {
        let data = Data("""
        {
          "platforms": [{
            "platform": "android", "status": "ready", "plan": [],
            "components": [{
              "id": "app-instance", "installed": true, "version": "1.0",
              "distribution": {
                "version": "1.1", "source": "https://example.com/package", "licenseId": "terms",
                "downloadBytes": 5000000000, "managed": true
              }
            }],
            "componentJobs": [{
              "id": "job-2", "platform": "android", "steps": ["remove"], "phase": "preparing", "component": "app-instance",
              "consecutiveFailures": 0, "startedAtMilliseconds": 1800000000250, "updatedAtMilliseconds": 1800000000250
            }]
          }],
          "disk": {"freeBytes": 9, "volume": "/"},
          "metadata": {"protocolVersion": {"major": 0, "minor": 9}, "correlationId": "c"}
        }
        """.utf8)
        let entry = try #require(try Self.map(data).platforms.first)
        #expect(entry.components == [
            TrailPlatformComponent(
                id: "app-instance", installed: true, version: "1.0",
                distribution: TrailComponentDistribution(
                    version: "1.1", source: "https://example.com/package", licenseID: "terms",
                    downloadBytes: 5_000_000_000, managed: true
                )
            ),
        ])
        #expect(entry.job == nil)
        #expect(entry.componentJobs.map(\.steps) == [[.remove]])
        #expect(entry.componentJobs.map(\.component) == ["app-instance"])
    }

    @Test("A running job and its plan map to the public model")
    func mapsSnapshot() throws {
        let snapshot = try Self.map(Self.document())
        let entry = try #require(snapshot.platforms.first)
        #expect(entry.platform == .ios)
        #expect(entry.status == .needsAction)
        #expect(entry.reason == .runtimeMissing)
        #expect(entry.toolchain?.version == "27.2")
        #expect(entry.system?.installed == false)
        #expect(entry.device?.modelID == "type")
        #expect(entry.plan.map(\.kind) == [.download, .createDevice])
        #expect(entry.plan[0].blockedBy == .insufficientDisk(needBytes: 12, freeBytes: 9))
        let job = try #require(entry.job)
        #expect(job.phase == .downloading)
        #expect(job.outcome == nil)
        #expect(job.bytesPerSecond == 2.5)
        #expect(job.startedAt == Date(timeIntervalSince1970: 1_800_000_000.25))
        #expect(snapshot.disk == TrailPlatformSetupDisk(freeBytes: 9, volume: "/"))
    }

    @Test("Every reason, phase and failure class the client declares is in the contract")
    func enumsMatchTheContract() throws {
        for reason in TrailPlatformSetupReason.allCases {
            let entry = try #require(try Self.map(Self.document(reason: reason.rawValue)).platforms.first)
            #expect(entry.reason == reason)
        }
        for phase in TrailPlatformSetupPhase.allCases {
            let job = try #require(try Self.map(Self.document(phase: phase.rawValue)).platforms.first?.job)
            #expect(job.phase == phase)
        }
        for failure in TrailPlatformSetupFailureClass.allCases {
            let data = Self.document(outcome: "failed", failureClass: failure.rawValue)
            #expect(try Self.map(data).platforms.first?.job?.outcome == .failed(failure))
        }
        for (wire, expected) in [
            ("succeeded", TrailPlatformSetupOutcome.succeeded),
            ("cancelled", .cancelled),
            ("interrupted", .interrupted),
        ] {
            #expect(try Self.map(Self.document(outcome: wire)).platforms.first?.job?.outcome == expected)
        }
        let toolchainBlock = try Self.map(Self.document(blockKind: "toolchain"))
        #expect(toolchainBlock.platforms.first?.plan.first?.blockedBy == .toolchain(reason: .xcodeUnsupported))
    }

    @Test("Licenses, components, step index and resume fields map; they default for an iOS document")
    func mapsExtensions() throws {
        let plain = try #require(try Self.map(Self.document()).platforms.first)
        #expect(plain.licenses.isEmpty)
        #expect(plain.plan[0].component == nil)
        #expect(plain.job?.stepIndex == nil)
        #expect(plain.job?.resumable == false)
        #expect(plain.job?.bytesResumedFrom == nil)

        let entry = try #require(try Self.map(Self.document(extras: true)).platforms.first)
        #expect(entry.licenses == [TrailPlatformSetupLicense(id: "android-sdk-license", accepted: false)])
        #expect(entry.plan[0].component == "platform-tools")
        #expect(entry.components == [
            TrailPlatformComponent(id: "platform-tools", installed: true, version: "37.0.1", path: "/opt/homebrew/bin/adb"),
            TrailPlatformComponent(id: "emulator", installed: false),
        ])
        #expect(plain.components.isEmpty)
        #expect(entry.job?.stepIndex == 1)
        #expect(entry.job?.resumable == true)
        #expect(entry.job?.bytesResumedFrom == 4)
        #expect(entry.job?.component == "app-instance")
        #expect(plain.job?.component == nil)

        let device = try Self.map(Self.document(blockKind: "device_in_use"))
        #expect(device.platforms.first?.plan.first?.blockedBy == .deviceInUse(deviceID: "emulator-5554"))
    }

    @Test("A failed outcome without its class is a protocol mismatch")
    func failedNeedsItsClass() throws {
        #expect(throws: TrailClientError.self) {
            try Self.map(Self.document(outcome: "failed"))
        }
    }
}
