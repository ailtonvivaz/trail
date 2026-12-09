import Testing
import TrailClient
import TrailInstallation

@testable import TrailCommandLine

@Suite struct TrailVersionTests {
    @Test("The version flag reports the product, protocol and build")
    func versionFlag() async {
        do {
            _ = try await TrailCommand.asyncParseAsRoot(["--version"])
            Issue.record("Expected ArgumentParser to terminate with the version message")
        } catch {
            let message = TrailCommand.message(for: error)
            let prefix = "\(TrailProduct.commandName) \(TrailProductVersion.current) (protocol \(TrailProtocolVersion.current), build "
            #expect(message.hasPrefix(prefix))
            #expect(message.hasSuffix(")"))
        }
    }
}
