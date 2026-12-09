import Testing
import TrailAndroidEmulator
import TrailAndroidShared
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared

struct AndroidClipboardToolProviderTests {
    @Test("Clipboard Unicode round-trips through the exact Session Runner connection")
    func unicodeRoundTrip() async throws {
        try await withAccessibilityClipboardSessionFixture(clipboard: "inicial") { fixture in
            let toolbox = try TrailToolbox(providers: [
                AndroidEmulatorToolsProvider(
                    environment: AndroidHostEnvironment(variables: [:]),
                ),
            ])
            let text = "Olá 👩🏽‍💻\n東京\u{0}fim"

            let write = try await toolbox.writeClipboard(text, using: fixture.handle.access)
            let read = try await toolbox.readClipboard(using: fixture.handle.access)

            #expect(write.byteCount == text.utf8.count)
            #expect(read.text == text)
            #expect(read.sessionID == fixture.handle.access.sessionID)

        }
    }

    @Test("Mismatched Runner write confirmation fails as a typed protocol error")
    func rejectsMismatchedByteCount() async throws {
        try await withAccessibilityClipboardSessionFixture(
            clipboardWriteByteCountAdjustment: 1,
        ) { fixture in
            let toolbox = try TrailToolbox(providers: [
                AndroidEmulatorToolsProvider(
                    environment: AndroidHostEnvironment(variables: [:]),
                ),
            ])

            do {
                _ = try await toolbox.writeClipboard("abc", using: fixture.handle.access)
                Issue.record("A mismatched byte count must not be accepted")
            } catch let error as TrailError {
                #expect(error.code == .protocolMismatch)
            }

        }
    }

    @Test("Clipboard discovery is ready without host ADB because the live Runner owns it")
    func runnerBackedCapabilityIsReady() throws {
        let provider = AndroidEmulatorToolsProvider(
            environment: AndroidHostEnvironment(variables: [:]),
        )

        let clipboard = try #require(
            provider.accessibilityClipboardCapabilities(
                accessibilityReady: true,
                clipboardReady: true,
                clipboardWriteReady: true,
            ).first { $0.id == .clipboard },
        )
        #expect(clipboard.status == .ready)
        #expect(clipboard.operations.map(\.id) == ["read", "write"])
        #expect(clipboard.operations.allSatisfy { $0.status == .ready })
    }

    @Test("Clipboard discovery degrades write when bounded guest transport is not proven")
    func legacyWriteIsNotAdvertisedReady() throws {
        let provider = AndroidEmulatorToolsProvider(
            environment: AndroidHostEnvironment(variables: [:]),
        )

        let clipboard = try #require(
            provider.accessibilityClipboardCapabilities(
                accessibilityReady: true,
                clipboardReady: true,
                clipboardWriteReady: false,
            ).first { $0.id == .clipboard },
        )

        #expect(clipboard.status == .degraded)
        #expect(clipboard.operations.first { $0.id == "read" }?.status == .ready)
        let write = try #require(clipboard.operations.first { $0.id == "write" })
        #expect(write.status == .unavailable)
        #expect(write.diagnostic?.code == "android_clipboard_write_unavailable")
    }
}
