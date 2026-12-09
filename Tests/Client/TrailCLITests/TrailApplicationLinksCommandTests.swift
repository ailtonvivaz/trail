import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailApplicationLinksCommandTests {
    @Test("app links save forwards the application, name, and URL")
    func saveForwards() async throws {
        let box = LinksRecorder()
        var applications = TrailCommandApplicationEnvironment.unavailable
        applications.saveDeepLink = { applicationID, name, url in
            box.value.withLock { $0 = "\(applicationID) \(name) \(url.absoluteString)" }
            return SavedDeepLinkCollection(
                applicationID: applicationID,
                links: [],
                metadata: .init(protocolVersion: .current, correlationID: "links")
            )
        }

        try await TrailCommand.execute(
            arguments: [
                "app", "links", "save", "com.example.Sample", "--name", "Checkout",
                "--url", "sample://checkout", "--json",
            ],
            environment: TrailCommandEnvironment(
                daemonStatus: { .stopped },
                ensureDaemon: { throw unexpected() },
                shutdownDaemon: { throw unexpected() },
                devices: { throw unexpected() },
                sessions: { throw unexpected() },
                probeSession: { _ in throw unexpected() },
                applications: applications,
                openSessionHold: { _ in throw unexpected() },
                waitForInterrupt: {},
                writeStandardOutput: { _ in },
                writeStandardError: { _ in }
            )
        )

        #expect(box.value.withLock { $0 } == "com.example.Sample Checkout sample://checkout")
    }
}

private final class LinksRecorder: Sendable {
    let value = Mutex("")
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected deep link CLI test operation.")
}
