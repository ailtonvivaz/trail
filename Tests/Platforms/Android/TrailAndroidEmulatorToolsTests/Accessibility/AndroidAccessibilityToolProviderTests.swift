import Testing
import TrailAndroidEmulator
import TrailAndroidShared
import TrailRuntime
import TrailTools

@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared

struct AndroidAccessibilityToolProviderTests {
    @Test("Runner accessibility DTO maps to the independent Trail accessibility contract")
    func mapsRunnerAccessibilityTree() async throws {
        try await withAccessibilityClipboardSessionFixture { fixture in
            let provider = AndroidEmulatorToolsProvider(
                environment: AndroidHostEnvironment(variables: [:]),
            )

            let payload = try await provider.accessibilityTree(
                for: ToolSessionContext(access: fixture.handle.access),
            )

            #expect(payload.nodes.count == 2)
            #expect(payload.nodes[0].role == "android.widget.FrameLayout")
            #expect(payload.nodes[1].parentIndex == 0)
            #expect(payload.nodes[1].identifier == "app:id/password")
            #expect(payload.nodes[1].secure)
            #expect(payload.nodes[1].value == nil)
            #expect(payload.geometry.scale == 3)
            let bounds = await fixture.connection.observedTreeBounds()
            #expect(bounds?.nodeCount == AccessibilityLimits.maximumNodeCount)
            #expect(bounds?.depth == AccessibilityLimits.maximumDepth)

        }
    }

    @Test("Hit-test forwards the exact normalized point and returns the assistive node")
    func forwardsHitTest() async throws {
        try await withAccessibilityClipboardSessionFixture { fixture in
            let provider = AndroidEmulatorToolsProvider(
                environment: AndroidHostEnvironment(variables: [:]),
            )
            let point = try NormalizedPoint(x: 0.5, y: 0.18)

            let payload = try await provider.accessibilityHitTest(
                at: point,
                for: ToolSessionContext(access: fixture.handle.access),
            )

            #expect(payload.node?.identifier == "app:id/password")
            #expect(payload.node?.secure == true)
            #expect(await fixture.connection.observedHitPoint() == point)

        }
    }

    @Test("Discovery keeps Runner accessibility ready while settings truthfully degrade without ADB")
    func truthfulCapabilityCatalogWithoutADB() throws {
        let provider = AndroidEmulatorToolsProvider(
            environment: AndroidHostEnvironment(variables: [:]),
        )

        let capabilities = provider.accessibilityClipboardCapabilities(
            accessibilityReady: true,
            clipboardReady: true,
            clipboardWriteReady: true,
        )
        let accessibility = try #require(capabilities.first { $0.id == .accessibility })
        #expect(accessibility.status == .degraded)
        #expect(accessibility.diagnostic != nil)
        #expect(accessibility.operations.first { $0.id == "tree" }?.status == .ready)
        #expect(accessibility.operations.first { $0.id == "hitTest" }?.status == .ready)
        #expect(accessibility.operations.first { $0.id == "settings.read" }?.status == .unavailable)
        #expect(accessibility.operations.first { $0.id == "settings.read" }?.diagnostic != nil)
    }

    @Test(
        "Settings are ready with ADB: the catalog lists only Android's own settings")
    func truthfulPartialSettingsCatalogWithADB() throws {
        let provider = AndroidEmulatorToolsProvider(
            tools: AndroidHostToolResolution(
                adb: AndroidResolvedHostTool(
                    tool: .adb,
                    executablePath: "/sdk/platform-tools/adb",
                    source: .explicitOverride,
                    searchAttempts: [],
                ),
                emulator: AndroidResolvedHostTool(
                    tool: .emulator,
                    executablePath: "/sdk/emulator/emulator",
                    source: .explicitOverride,
                    searchAttempts: [],
                ),
            ),
            commandExecutor: AccessibilityNeverCommandExecutor(),
        )

        let capabilities = provider.accessibilityClipboardCapabilities(
            accessibilityReady: true,
            clipboardReady: true,
            clipboardWriteReady: true,
        )
        let accessibility = try #require(capabilities.first { $0.id == .accessibility })
        #expect(accessibility.status == .ready)
        #expect(accessibility.diagnostic == nil)
        #expect(accessibility.operations.first { $0.id == "tree" }?.status == .ready)
        let settingsRead = try #require(
            accessibility.operations.first { $0.id == "settings.read" },
        )
        #expect(settingsRead.status == .ready)
        #expect(settingsRead.diagnostic == nil)
    }
}

private struct AccessibilityNeverCommandExecutor: AndroidCommandExecuting {
    func run(
        _: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        throw TrailError(code: .internal, message: "No command was expected in capability discovery.")
    }
}
