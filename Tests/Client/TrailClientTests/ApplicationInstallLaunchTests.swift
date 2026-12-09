import Foundation
import Testing
@testable import TrailClient

@Suite("Application install then launch")
struct ApplicationInstallLaunchTests {
    private func receipt(_ operation: ApplicationOperation, applicationID: String?) -> ApplicationOperationReceipt {
        ApplicationOperationReceipt(
            operation: operation,
            deviceID: "ios:one",
            applicationID: applicationID,
            selectedApplicationID: nil,
            sessionID: "session",
            generation: 1,
            sequence: 1,
            metadata: ResponseMetadata(protocolVersion: .current, correlationID: "corr")
        )
    }

    @Test("launches the application identifier the install reported and returns both receipts")
    func launchesInstalledApplication() async throws {
        let launched = Locked<[String]>([])
        let result = try await ApplicationInstallLaunch.perform(
            install: { receipt(.install, applicationID: "com.example.Sample") },
            launch: { id in
                launched.append(id)
                return receipt(.launch, applicationID: id)
            }
        )
        #expect(launched.value == ["com.example.Sample"])
        #expect(result.install.operation == .install)
        #expect(result.launch.operation == .launch)
    }

    @Test("a failed install never launches")
    func installFailureStops() async {
        let launched = Locked<[String]>([])
        await #expect(throws: TrailClientError.self) {
            _ = try await ApplicationInstallLaunch.perform(
                install: { throw TrailClientError(code: .deviceNotReady, message: "no") },
                launch: { id in
                    launched.append(id)
                    return receipt(.launch, applicationID: id)
                }
            )
        }
        #expect(launched.value.isEmpty)
    }

    @Test("an install that reports no identifier fails instead of launching the selected app")
    func missingIdentifier() async {
        let launched = Locked<[String]>([])
        await #expect(throws: TrailClientError.self) {
            _ = try await ApplicationInstallLaunch.perform(
                install: { receipt(.install, applicationID: nil) },
                launch: { id in
                    launched.append(id)
                    return receipt(.launch, applicationID: id)
                }
            )
        }
        #expect(launched.value.isEmpty)
    }
}

private final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value
    init(_ value: Value) { storage = value }
    var value: Value { lock.withLock { storage } }
    func append<Element>(_ element: Element) where Value == [Element] {
        lock.withLock { storage.append(element) }
    }
}
