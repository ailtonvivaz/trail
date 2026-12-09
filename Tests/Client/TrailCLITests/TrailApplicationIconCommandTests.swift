import Foundation
import Synchronization
import Testing
import TrailClient
@testable import TrailCommandLine

struct TrailApplicationIconCommandTests {
    @Test("app icon --output writes the image; without an image it fails")
    func writesIcon() async throws {
        let written = IconRecorder()
        var applications = TrailCommandApplicationEnvironment.unavailable
        applications.icon = { _, applicationID in
            ApplicationIconResult(
                descriptor: ApplicationIconDescriptor(
                    applicationID: applicationID,
                    availability: applicationID == "com.example.Sample"
                        ? .available : .unavailable(.iconNotDeclared),
                    mediaType: "image/png",
                    byteCount: 3,
                    sha256: nil,
                    revision: nil
                ),
                data: applicationID == "com.example.Sample" ? Data([1, 2, 3]) : nil,
                metadata: .init(protocolVersion: .current, correlationID: "icon")
            )
        }
        let environment = TrailCommandEnvironment(
            variables: ["TRAIL_DEVICE": "7639d677"],
            daemonStatus: { .stopped },
            ensureDaemon: { throw unexpected() },
            shutdownDaemon: { throw unexpected() },
            devices: { throw unexpected() },
            sessions: { throw unexpected() },
            probeSession: { _ in throw unexpected() },
            applications: applications,
            openSessionHold: { _ in throw unexpected() },
            currentDirectory: URL(fileURLWithPath: "/work", isDirectory: true),
            writeFile: { data, url, _ in written.value.withLock { $0 = "\(url.path) \(data.count)" } },
            waitForInterrupt: {},
            writeStandardOutput: { _ in },
            writeStandardError: { _ in }
        )

        try await TrailCommand.execute(
            arguments: ["app", "icon", "com.example.Sample", "--output", "icon.png"],
            environment: environment
        )
        await #expect(throws: (any Error).self) {
            try await TrailCommand.execute(
                arguments: ["app", "icon", "com.example.NoIcon", "--output", "none.png"],
                environment: environment
            )
        }

        #expect(written.value.withLock { $0 } == "/work/icon.png 3")
    }
}

private final class IconRecorder: Sendable {
    let value = Mutex("")
}

private func unexpected() -> TrailClientError {
    TrailClientError(code: .internal, message: "Unexpected icon CLI test operation.")
}
