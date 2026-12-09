import Testing
import TrailAndroidEmulator
@testable import TrailAndroidEmulatorTools
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android Emulator Permissions Tools")
struct AndroidEmulatorPermissionsToolProviderTests {
    @Test("Discovery exposes best-effort reset without degrading list or set")
    func truthfulDiscovery() throws {
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: AndroidEnvironmentCommandExecutor(),
        )

        let permissions = try #require(
            provider.environmentCapabilities.first { $0.id == .permissions },
        )
        #expect(permissions.status == .degraded)
        #expect(permissions.operations.map(\.id) == ["list", "reset", "set"])
        #expect(permissions.operations.map(\.status) == [.ready, .degraded, .ready])
        #expect(permissions.operations[1].diagnostic?.code == "android_permissions_reset_best_effort")
        #expect(permissions.diagnostic?.code == "android_permissions_reset_best_effort")
    }

    @Test("Parser stays inside runtime permissions and keeps the first user catalog")
    func parserScopesAndDeduplicates() {
        let parsed = AndroidRuntimePermissionParser().parse(dumpsysSample + dumpsysSample)

        #expect(parsed.count == 7)
        #expect(parsed.first == AndroidRuntimePermission(
            name: "android.permission.READ_CALENDAR",
            granted: false,
            flags: " USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED",
        ))
        #expect(!parsed.contains { $0.name == "android.permission.INTERNET" })
    }

    @Test(
        "Native permission groups fold to the canonical Android status",
        arguments: PermissionFoldCase.allCases,
    )
    private func foldsNativeGroups(_ sample: PermissionFoldCase) {
        #expect(
            AndroidRuntimePermissionParser.fold(
                kind: sample.kind,
                permissions: sample.permissions,
            ) == sample.expected,
        )
    }

    @Test("List uses dumpsys package and publishes a deterministic folded catalog")
    func listsFoldedCatalog() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [dumpsysSample])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            let payload = try await provider.listPermissions(bundleID: bundleID, for: fixture.context)

            let camera = try #require(payload.permissions.first { $0.kind == .camera })
            #expect(camera.status == .denied)
            #expect(camera.settableStatuses == [.notDetermined, .denied, .granted])
            #expect(camera.nativeIdentifiers == ["android.permission.CAMERA"])
            let location = try #require(payload.permissions.first { $0.kind == .location })
            #expect(location.status == .notDetermined)
            #expect(location.settableStatuses == [
                .notDetermined, .denied, .grantedApproximate, .granted,
            ])
            let unknown = try #require(payload.permissions.first { $0.kind == .unknown })
            #expect(unknown.settableStatuses.isEmpty)
            #expect(unknown.note != nil)

            let commands = await executor.recordedArguments()
            #expect(commands.contains([
                "-s", serial, "shell", "dumpsys", "package", bundleID,
            ]))
        }
    }

    @Test("Toolbox accepts independent read-only entries for unknown native permissions")
    func preservesUnknownNativePermissionsIndependently() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [unknownPermissionsDumpsys])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        let toolbox = try TrailToolbox(providers: [provider])
        try await withAndroidEnvironmentSessionFixture { fixture in

            let payload = try await toolbox.listPermissions(
                bundleID: bundleID,
                using: fixture.handle.access,
            )

            let unknown = payload.permissions.filter { $0.kind == .unknown }
            #expect(unknown.count == 2)
            let granted = try #require(unknown.first {
                $0.nativeIdentifiers == ["com.example.permission.FUTURE_GRANTED"]
            })
            let denied = try #require(unknown.first {
                $0.nativeIdentifiers == ["com.example.permission.FUTURE_DENIED"]
            })
            #expect(granted.status == .granted)
            #expect(denied.status == .denied)
            let allUnknownPermissionsAreReadOnly = unknown.reduce(true) {
                $0 && $1.settableStatuses.isEmpty
            }
            #expect(allUnknownPermissionsAreReadOnly)
            #expect(!unknown.contains { $0.status == .mixed })
        }
    }

    @Test("Grant invokes pm grant and confirms the resulting catalog")
    func grantsAndConfirms() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [
            cameraDumpsys(granted: false, flags: "USER_FIXED"),
            cameraDumpsys(granted: true, flags: "USER_SET"),
        ])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            let payload = try await provider.setPermission(
                bundleID: bundleID,
                kind: .camera,
                status: .granted,
                for: fixture.context,
            )

            #expect(payload.permissions.first?.status == .granted)
            #expect(await executor.recordedArguments().contains([
                "-s", serial, "shell", "pm", "grant", "--user", "0", bundleID, "android.permission.CAMERA",
            ]))
        }
    }

    @Test("Approximate location revokes precise and grants coarse access")
    func setsApproximateLocation() async throws {
        let current = locationDumpsys(fine: false, coarse: false, background: false)
        let confirmed = locationDumpsys(fine: false, coarse: true, background: false)
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [current, confirmed])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            let payload = try await provider.setPermission(
                bundleID: bundleID,
                kind: .location,
                status: .grantedApproximate,
                for: fixture.context,
            )

            let arguments = await executor.recordedArguments()
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "revoke", "--user", "0", bundleID,
                "android.permission.ACCESS_FINE_LOCATION",
            ]))
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "grant", "--user", "0", bundleID,
                "android.permission.ACCESS_COARSE_LOCATION",
            ]))
            #expect(payload.permissions.first?.status == .grantedApproximate)
        }
    }

    @Test("Deny revokes and marks the native permission user-fixed")
    func deniesDeterministically() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [
            cameraDumpsys(granted: true, flags: "USER_SET"),
            cameraDumpsys(granted: false, flags: "USER_FIXED"),
        ])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            let payload = try await provider.setPermission(
                bundleID: bundleID,
                kind: .camera,
                status: .denied,
                for: fixture.context,
            )

            let arguments = await executor.recordedArguments()
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "revoke", "--user", "0", bundleID,
                "android.permission.CAMERA",
            ]))
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "set-permission-flags", "--user", "0", bundleID,
                "android.permission.CAMERA", "user-fixed",
            ]))
            #expect(payload.permissions.first?.status == .denied)
        }
    }

    @Test("Reset continues after a hard-restricted native permission fails")
    func resetIsBestEffortPerNativePermission() async throws {
        let sample = cameraAndMicrophoneDumpsys
        let executor = AndroidEnvironmentCommandExecutor(
            dumpsysOutputs: [sample, sample],
            failingArgumentSuffixes: [[
                "pm", "revoke", "--user", "0", bundleID, "android.permission.CAMERA",
            ]],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            _ = try await provider.resetPermissions(bundleID: bundleID, for: fixture.context)

            let arguments = await executor.recordedArguments()
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "revoke", "--user", "0", bundleID,
                "android.permission.RECORD_AUDIO",
            ]))
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "clear-permission-flags", "--user", "0", bundleID,
                "android.permission.RECORD_AUDIO", "user-set", "user-fixed",
            ]))
        }
    }

    @Test("Global reset leaves read-only unmapped runtime permissions untouched")
    func resetSkipsUnknownRuntimePermissions() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [
            resetWithUnknownPermissionsDumpsys, resetWithUnknownPermissionsDumpsys,
        ])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            _ = try await provider.resetPermissions(bundleID: bundleID, for: fixture.context)

            let arguments = await executor.recordedArguments()
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "revoke", "--user", "0", bundleID,
                "android.permission.CAMERA",
            ]))
            #expect(arguments.contains([
                "-s", serial, "shell", "pm", "clear-permission-flags", "--user", "0", bundleID,
                "android.permission.CAMERA", "user-set", "user-fixed",
            ]))
            for nativePermission in [
                "com.example.permission.FUTURE_GRANTED",
                "com.example.permission.FUTURE_DENIED",
            ] {
                #expect(!arguments.contains([
                    "-s", serial, "shell", "pm", "revoke", "--user", "0", bundleID, nativePermission,
                ]))
                #expect(!arguments.contains([
                    "-s", serial, "shell", "pm", "clear-permission-flags", "--user", "0", bundleID,
                    nativePermission, "user-set", "user-fixed",
                ]))
            }
        }
    }

    @Test("Set rejects read-only unknown permissions without issuing a mutation")
    func rejectsSettingUnknownPermissionWithoutMutation() async throws {
        let executor = AndroidEnvironmentCommandExecutor(dumpsysOutputs: [unknownPermissionsDumpsys])
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                _ = try await provider.setPermission(
                    bundleID: bundleID,
                    kind: .unknown,
                    status: .granted,
                    for: fixture.context,
                )
                Issue.record("Expected an unknown permission kind to remain read-only")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            let arguments = await executor.recordedArguments()
            #expect(!arguments.contains { $0.count > 3 && $0[3] == "pm" })
        }
    }

    @Test("A total native mutation failure remains a typed unknown outcome")
    func totalSetFailureIsTyped() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            dumpsysOutputs: [cameraDumpsys(granted: false, flags: "")],
            failingArgumentSuffixes: [[
                "pm", "grant", "--user", "0", bundleID, "android.permission.CAMERA",
            ]],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                _ = try await provider.setPermission(
                    bundleID: bundleID,
                    kind: .camera,
                    status: .granted,
                    for: fixture.context,
                )
                Issue.record("Expected a total native mutation failure")
            } catch let error as TrailError {
                #expect(error.code == .actionOutcomeUnknown)
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

        }
    }

    @Test("List fails closed when the emulator boot identity changes")
    func listObservesBootFence() async throws {
        let executor = AndroidEnvironmentCommandExecutor(
            verificationBootIdentities: [
                "123e4567-e89b-42d3-a456-426614174000",
                "223e4567-e89b-42d3-a456-426614174000",
            ],
            dumpsysOutputs: [dumpsysSample],
        )
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                _ = try await provider.listPermissions(bundleID: bundleID, for: fixture.context)
                Issue.record("Expected a changed boot identity to fail closed")
            } catch let error as TrailError {
                #expect(error.code == .deviceChanged)
                #expect(error.retryable)
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

        }
    }

    @Test("Unsafe application identity is rejected before ADB resolution")
    func rejectsUnsafeBundleIDBeforeADB() async throws {
        let executor = AndroidEnvironmentCommandExecutor()
        let provider = AndroidEmulatorToolsProvider(
            tools: androidEnvironmentHostTools(),
            commandExecutor: executor,
        )
        try await withAndroidEnvironmentSessionFixture { fixture in

            do {
                _ = try await provider.listPermissions(
                    bundleID: "com.example; rm -rf /",
                    for: fixture.context,
                )
                Issue.record("Expected the unsafe bundle identifier to fail")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
            } catch {
                Issue.record("Expected TrailError, received \(error)")
            }

            #expect(await executor.recordedArguments().isEmpty)
        }
    }
}

private let bundleID = "com.example.app.activities"
private let serial = "emulator-5554"

private let dumpsysSample = """
    install permissions:
      android.permission.INTERNET: granted=true
      runtime permissions:
        android.permission.READ_CALENDAR: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.POST_NOTIFICATIONS: granted=true, flags=[ USER_SET|USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.ACCESS_FINE_LOCATION: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.ACCESS_COARSE_LOCATION: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.CAMERA: granted=false, flags=[ USER_FIXED|USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.RECORD_AUDIO: granted=false, flags=[]
        com.example.permission.FUTURE: granted=true, flags=[ USER_SET]
    enabledComponents:
"""

private let unknownPermissionsDumpsys = """
    runtime permissions:
      com.example.permission.FUTURE_GRANTED: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_DENIED: granted=false, flags=[ USER_FIXED]
    enabledComponents:
"""

private let resetWithUnknownPermissionsDumpsys = """
    runtime permissions:
      android.permission.CAMERA: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_GRANTED: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_DENIED: granted=false, flags=[ USER_FIXED]
    enabledComponents:
"""

private func cameraDumpsys(granted: Bool, flags: String) -> String {
    """
      runtime permissions:
        android.permission.CAMERA: granted=\(granted), flags=[\(flags)]
      enabledComponents:
    """
}

private func locationDumpsys(fine: Bool, coarse: Bool, background: Bool) -> String {
    """
      runtime permissions:
        android.permission.ACCESS_FINE_LOCATION: granted=\(fine), flags=[USER_SET]
        android.permission.ACCESS_COARSE_LOCATION: granted=\(coarse), flags=[USER_SET]
        android.permission.ACCESS_BACKGROUND_LOCATION: granted=\(background), flags=[USER_SET]
      enabledComponents:
    """
}

private let cameraAndMicrophoneDumpsys = """
  runtime permissions:
    android.permission.CAMERA: granted=true, flags=[USER_SET]
    android.permission.RECORD_AUDIO: granted=true, flags=[USER_SET]
  enabledComponents:
"""

private enum PermissionFoldCase: CaseIterable, Sendable, CustomTestStringConvertible {
    case granted
    case denied
    case notDetermined
    case approximateLocation
    case preciseLocation
    case alwaysLocation
    case mixed
    case deniedMixedWithAsk

    var kind: PermissionKind {
        switch self {
        case .approximateLocation, .preciseLocation, .alwaysLocation: .location
        case .mixed, .deniedMixedWithAsk: .contacts
        case .granted, .denied, .notDetermined: .camera
        }
    }

    var permissions: [AndroidRuntimePermission] {
        switch self {
        case .granted:
            [permission("CAMERA", granted: true, flags: "USER_SET")]
        case .denied:
            [permission("CAMERA", granted: false, flags: "USER_FIXED")]
        case .notDetermined:
            [permission("CAMERA", granted: false, flags: "")]
        case .approximateLocation:
            [
                permission("ACCESS_FINE_LOCATION", granted: false, flags: "USER_SET"),
                permission("ACCESS_COARSE_LOCATION", granted: true, flags: "USER_SET"),
            ]
        case .preciseLocation:
            [
                permission("ACCESS_FINE_LOCATION", granted: true, flags: "USER_SET"),
                permission("ACCESS_COARSE_LOCATION", granted: true, flags: "USER_SET"),
            ]
        case .alwaysLocation:
            [
                permission("ACCESS_FINE_LOCATION", granted: true, flags: "USER_SET"),
                permission("ACCESS_COARSE_LOCATION", granted: true, flags: "USER_SET"),
                permission("ACCESS_BACKGROUND_LOCATION", granted: true, flags: "USER_SET"),
            ]
        case .mixed:
            [
                permission("READ_CONTACTS", granted: true, flags: "USER_SET"),
                permission("WRITE_CONTACTS", granted: false, flags: ""),
            ]
        case .deniedMixedWithAsk:
            [
                permission("READ_CONTACTS", granted: false, flags: "USER_SET"),
                permission("WRITE_CONTACTS", granted: false, flags: ""),
            ]
        }
    }

    var expected: PermissionStatus {
        switch self {
        case .granted, .preciseLocation: .granted
        case .denied, .deniedMixedWithAsk: .denied
        case .notDetermined: .notDetermined
        case .approximateLocation: .grantedApproximate
        case .alwaysLocation: .grantedAlways
        case .mixed: .mixed
        }
    }

    var testDescription: String { String(describing: self) }

    private func permission(
        _ suffix: String,
        granted: Bool,
        flags: String,
    ) -> AndroidRuntimePermission {
        AndroidRuntimePermission(
            name: "android.permission.\(suffix)",
            granted: granted,
            flags: flags,
        )
    }
}
