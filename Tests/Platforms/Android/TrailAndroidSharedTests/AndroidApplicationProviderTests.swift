import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android Emulator Application provider")
struct AndroidApplicationProviderTests {
    @Test("Lists launchable applications, deduplicates activities, and classifies user packages")
    func listsLaunchableApplications() async throws {
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.queryActivitiesArguments,
                stdout: """
                com.example.Sample/.MainActivity\r
                com.android.settings/.Settings\r
                com.example.Sample/.DeepLinkActivity\r
                app.vivaz.trail.runner/.RunnerActivity\r
                app.vivaz.trail.runner.test/.TestActivity\r
                """
            ),
            .success(
                arguments: Self.thirdPartyArguments,
                stdout: "package:com.example.Sample\r\npackage:app.vivaz.trail.runner\r\n"
            ),
            .success(
                arguments: Self.versionsArguments(["com.example.Sample"]),
                stdout: "PKG com.example.Sample\r\n    versionCode=41 minSdk=24 targetSdk=36\r\n    versionName=2.3 beta\r\n"
            ),
        ])

        let labels = ApplicationIconCommandExecutor(outcomes: [
            .result(.success(stdout: Data("""
            {"applications":[{"applicationID":"com.example.Sample","label":" Sample, Inc.\\n"},\
            {"applicationID":"com.android.settings","label":"Settings"},\
            {"applicationID":"com.example.Blank","label":"  "}]}
            """.utf8))),
        ])

        let applications = try await makeProvider(executor, iconExecutor: labels).listInstalledApplications()

        #expect(applications.map(\.applicationID) == ["com.android.settings", "com.example.Sample"])
        let user = try #require(applications.first { $0.applicationID == "com.example.Sample" })
        #expect(user.name == "Sample, Inc.")
        #expect(applications.first { $0.applicationID == "com.android.settings" }?.name == "Settings")
        #expect(await labels.invocations().map(\.command.arguments) == [Self.labelsArguments])
        #expect(user.isSystem == false)
        #expect(user.bundlePath == nil)
        #expect(user.version == "2.3 beta")
        #expect(user.build == "41")
        let system = try #require(applications.first { $0.applicationID == "com.android.settings" })
        #expect(system.isSystem)
        #expect(applications.allSatisfy { !$0.applicationID.hasPrefix(Self.runnerApplicationID) })

        let invocations = await executor.invocations()
        #expect(invocations.map(\.command.arguments) == [
            Self.queryActivitiesArguments,
            Self.thirdPartyArguments,
            Self.versionsArguments(["com.example.Sample"]),
        ])
        #expect(invocations.allSatisfy { $0.command.executable == Self.adbPath })
        #expect(invocations.allSatisfy { $0.timeoutNanoseconds == Self.commandTimeout })
        #expect(invocations.allSatisfy { $0.command.outputLimitBytes == Self.inventoryOutputLimit })
    }

    @Test("Without the Runner's labels, applications keep their package name")
    func labelsUnavailableKeepPackageNames() async throws {
        let outcomes: [ApplicationIconCommandOutcome] = [
            .result(AndroidScreenshotCommandResult(
                termination: .exited(1),
                standardOutput: Data(),
                standardError: Data("Error while accessing provider".utf8)
            )),
            .result(.success(stdout: Data("not json".utf8))),
        ]
        for outcome in outcomes {
            let executor = ApplicationCommandExecutor(stubs: [
                .success(arguments: Self.queryActivitiesArguments, stdout: "com.example.Sample/.MainActivity\r\n"),
                .success(arguments: Self.thirdPartyArguments, stdout: "package:com.example.Sample\r\n"),
            ])
            let labels = ApplicationIconCommandExecutor(outcomes: [outcome])
            let applications = try await makeProvider(executor, iconExecutor: labels).listInstalledApplications()
            #expect(applications.map(\.name) == ["com.example.Sample"])
        }
    }

    @Test("Malformed launchable and classification inventories fail closed")
    func malformedInventoriesFailClosed() async throws {
        let malformedLaunchables = ApplicationCommandExecutor(stubs: [
            .success(arguments: Self.queryActivitiesArguments, stdout: "not-a-component\n"),
            .success(arguments: Self.thirdPartyArguments, stdout: "package:com.example.Sample\n"),
        ])
        let launchableError = await captureTrailError {
            _ = try await makeProvider(malformedLaunchables).listInstalledApplications()
        }
        #expect(launchableError?.code == .protocolMismatch)

        let malformedClassification = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.queryActivitiesArguments,
                stdout: "com.example.Sample/.MainActivity\n"
            ),
            .success(arguments: Self.thirdPartyArguments, stdout: "com.example.Sample\n"),
        ])
        let classificationError = await captureTrailError {
            _ = try await makeProvider(malformedClassification).listInstalledApplications()
        }
        #expect(classificationError?.code == .protocolMismatch)
    }

    @Test("The explicit no-activities response produces an empty launchable inventory")
    func emptyLaunchableInventory() async throws {
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: Self.queryActivitiesArguments, stdout: "No activities found\r\n"),
            .success(
                arguments: Self.thirdPartyArguments,
                stdout: "package:com.example.Headless\r\n"
            ),
        ])

        let applications = try await makeProvider(executor).listInstalledApplications()

        #expect(applications.isEmpty)
    }

    @Test("A failed inventory probe does not return a partial application list")
    func inventoryProbeFailureFailsClosed() async {
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.queryActivitiesArguments,
                stdout: "com.example.Sample/.MainActivity\n"
            ),
            .result(
                arguments: Self.thirdPartyArguments,
                .failure(stderr: "error: device offline")
            ),
        ])

        let error = await captureTrailError {
            _ = try await makeProvider(executor).listInstalledApplications()
        }

        #expect(error?.code == .hostTransportUnavailable)
        #expect(error?.retryable == true)
        #expect(error?.details.contains(.init(key: "operation", value: "list")) == true)
    }

    @Test("Installs a regular local APK with replace semantics and the longer deadline")
    func installsAPK() async throws {
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let arguments = Self.adb(["install", "--user", "0", "-r", fixture.url.path])
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: arguments,
                stdout: "Performing Streamed Install\nSuccess\n"
            ),
        ])

        try await makeProvider(executor).installApplication(at: fixture.url)

        let invocation = try #require(await executor.invocations().first)
        #expect(invocation.command.executable == Self.adbPath)
        #expect(invocation.command.arguments == arguments)
        #expect(invocation.command.outputLimitBytes == Self.commandOutputLimit)
        #expect(invocation.timeoutNanoseconds == Self.installTimeout)
    }

    @Test("A secondary current user is named in the package and activity commands, asked once")
    func carriesTheCurrentUser() async throws {
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let install = Self.adb(["install", "--user", "150", "-r", fixture.url.path])
        let executor = ApplicationCommandExecutor(
            stubs: [
                .success(arguments: install, stdout: "Success\n"),
                .success(
                    arguments: Self.adb(["shell", "am", "force-stop", "--user", "150", Self.sampleApplicationID])
                ),
                .success(arguments: Self.adb(["shell", "pm", "path", "--user", "150", Self.sampleApplicationID]), stdout: Self.installedPackagePath),
            ],
            currentUser: "150\n"
        )
        let provider = makeProvider(executor)

        try await provider.installApplication(at: fixture.url)
        try await provider.terminateApplication(Self.sampleApplicationID)

        #expect(await executor.userQueryCount == 1)
        #expect(await executor.arguments().first == install)
    }

    @Test("Extracts a real PNG through the Runner metadata provider with bounded binary output")
    func extractsApplicationIcon() async throws {
        let commandExecutor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 42, lastUpdateTime: 1_000)
            ),
        ])
        let iconExecutor = ApplicationIconCommandExecutor(outcomes: [
            .result(.success(stdout: Self.png(suffix: 1))),
        ])
        let provider = makeProvider(commandExecutor, iconExecutor: iconExecutor)

        let icon = try await provider.applicationIcon(Self.sampleApplicationID)

        #expect(icon.descriptor.availability == .available)
        #expect(icon.descriptor.mediaType == "image/png")
        #expect(icon.descriptor.byteCount == icon.data?.count)
        #expect(icon.descriptor.sha256 == icon.descriptor.revision)
        let invocations = await iconExecutor.invocations()
        let invocation = try #require(invocations.first)
        #expect(invocation.command.arguments == Self.iconBinaryArguments(Self.sampleApplicationID))
        #expect(invocation.command.standardOutputLimitBytes == ApplicationIconLimits.maximumPayloadBytes)
        #expect(invocation.timeoutNanoseconds == Self.commandTimeout)
    }

    @Test("Matching package revision reuses the session-scoped icon cache")
    func cachesApplicationIconByPackageRevision() async throws {
        let commandExecutor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 42, lastUpdateTime: 1_000)
            ),
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 42, lastUpdateTime: 1_000)
            ),
        ])
        let iconExecutor = ApplicationIconCommandExecutor(outcomes: [
            .result(.success(stdout: Self.png(suffix: 1))),
        ])
        let provider = makeProvider(commandExecutor, iconExecutor: iconExecutor)

        let first = try await provider.applicationIcon(Self.sampleApplicationID)
        let second = try await provider.applicationIcon(Self.sampleApplicationID)

        #expect(first == second)
        let invocationCount = await iconExecutor.invocations().count
        #expect(invocationCount == 1)
    }

    @Test("Package revision change invalidates the icon cache")
    func invalidatesApplicationIconRevision() async throws {
        let commandExecutor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 42, lastUpdateTime: 1_000)
            ),
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 43, lastUpdateTime: 2_000)
            ),
        ])
        let iconExecutor = ApplicationIconCommandExecutor(outcomes: [
            .result(.success(stdout: Self.png(suffix: 1))),
            .result(.success(stdout: Self.png(suffix: 2))),
        ])
        let provider = makeProvider(commandExecutor, iconExecutor: iconExecutor)

        let first = try await provider.applicationIcon(Self.sampleApplicationID)
        let second = try await provider.applicationIcon(Self.sampleApplicationID)

        #expect(first.descriptor.revision != second.descriptor.revision)
        let invocationCount = await iconExecutor.invocations().count
        #expect(invocationCount == 2)
    }

    @Test("Icon payload overflow and invalid bytes remain typed unavailability")
    func iconPayloadFailuresAreTyped() async throws {
        let commandExecutor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 42, lastUpdateTime: 1_000)
            ),
            .success(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                stdout: Self.installedPackagePath
            ),
            .success(
                arguments: Self.iconMetadataArguments(Self.sampleApplicationID),
                stdout: Self.iconMetadata(versionCode: 43, lastUpdateTime: 2_000)
            ),
        ])
        let iconExecutor = ApplicationIconCommandExecutor(outcomes: [
            .commandError(.outputLimitExceeded),
            .result(.success(stdout: Data("not an image".utf8))),
        ])
        let provider = makeProvider(commandExecutor, iconExecutor: iconExecutor)

        let oversized = try await provider.applicationIcon(Self.sampleApplicationID)
        let invalid = try await provider.applicationIcon(Self.sampleApplicationID)

        #expect(oversized.descriptor.availability == .unavailable(.payloadTooLarge))
        #expect(invalid.descriptor.availability == .unavailable(.invalidImage))
    }

    @Test("An uninstalled package returns typed icon unavailability")
    func iconForUninstalledApplication() async throws {
        let commandExecutor = ApplicationCommandExecutor(stubs: [
            .result(
                arguments: Self.packagePathArguments(Self.sampleApplicationID),
                .failure()
            ),
        ])
        let provider = makeProvider(commandExecutor)

        let icon = try await provider.applicationIcon(Self.sampleApplicationID)

        #expect(icon.descriptor.availability == .unavailable(.applicationNotInstalled))
    }

    @Test("Rejects non-local, missing, non-APK, and directory install artifacts before ADB")
    func rejectsInvalidAPKArtifacts() async throws {
        let wrongExtension = try TemporaryApplicationArtifact(extension: "zip", kind: .file)
        defer { wrongExtension.remove() }
        let directory = try TemporaryApplicationArtifact(extension: "apk", kind: .directory)
        defer { directory.remove() }
        let missing = directory.url
            .deletingLastPathComponent()
            .appendingPathComponent("missing.apk")
        let remote = try #require(URL(string: "https://example.invalid/Sample.apk"))
        let executor = ApplicationCommandExecutor(stubs: [])
        let provider = makeProvider(executor)

        for url in [wrongExtension.url, directory.url, missing, remote] {
            let error = await captureTrailError {
                try await provider.installApplication(at: url)
            }
            #expect(error?.code == .invalidArgument)
        }
        #expect(await executor.invocations().isEmpty)
    }

    @Test("Uninstall validates installation before issuing tokenized ADB argv")
    func uninstallsApplication() async throws {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let uninstall = Self.adb(["uninstall", "--user", "0", applicationID])
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: uninstall, stdout: "Success\n"),
        ])

        try await makeProvider(executor).uninstallApplication(applicationID)

        #expect(await executor.arguments() == [path, uninstall])
    }

    @Test("Uninstall maps an absent package before ambiguous ADB failure text")
    func uninstallAbsentApplication() async {
        let applicationID = "com.example.Missing"
        let path = Self.packagePathArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).uninstallApplication(applicationID)
        }

        #expect(error?.code == .applicationNotInstalled)
        #expect(await executor.arguments() == [path])
    }

    @Test("Ambiguous uninstall failure remains a native capability failure")
    func ambiguousUninstallFailureIsNotMissing() async {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let uninstall = Self.adb(["uninstall", "--user", "0", applicationID])
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .result(
                arguments: uninstall,
                .success(stdout: "Failure [DELETE_FAILED_INTERNAL_ERROR]\n")
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).uninstallApplication(applicationID)
        }

        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.code != .applicationNotInstalled)
    }

    @Test("Launch validates installation, resolves the final component, and starts it explicitly")
    func launchesApplication() async throws {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let resolve = Self.resolveArguments(applicationID)
        let start = Self.startArguments("com.example.Sample/.MainActivity")
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: resolve, stdout: "com.example.Sample/.MainActivity\r\n"),
            .success(arguments: start, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).launchApplication(applicationID, options: .init())

        #expect(await executor.arguments() == [path, resolve, start])
    }

    @Test("Relaunch performs the installation fences, force-stop, resolve, and start in order")
    func relaunchesApplication() async throws {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let stop = Self.forceStopArguments(applicationID)
        let resolve = Self.resolveArguments(applicationID)
        let start = Self.startArguments("com.example.Sample/.MainActivity")
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: stop),
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: resolve, stdout: "com.example.Sample/.MainActivity\n"),
            .success(arguments: start, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).launchApplication(
            applicationID,
            options: .init(relaunch: true)
        )

        #expect(await executor.arguments() == [path, stop, path, resolve, start])
    }

    @Test("Android rejects launch arguments without running any native command")
    func rejectsLaunchArguments() async {
        let executor = ApplicationCommandExecutor(stubs: [])

        let error = await captureTrailError {
            try await makeProvider(executor).launchApplication(
                "com.example.Sample",
                options: .init(arguments: ["--uitest"])
            )
        }

        #expect(error?.code == .inputUnsupported)
        #expect(error?.details.contains(.init(key: "field", value: "arguments")) == true)
        #expect(await executor.invocations().isEmpty)
    }

    @Test(
        "Activate focuses an existing task from package-affinity and intent forms",
        arguments: TaskFixture.fixtures
    )
    fileprivate func activatesExistingTask(_ fixture: TaskFixture) async throws {
        let applicationID = "com.trail.sample.nativeandroid"
        let pidof = Self.pidofArguments(applicationID)
        let dumpsys = Self.dumpsysArguments(applicationID)
        let focus = Self.focusArguments(fixture.taskID)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: pidof, stdout: "4548\n"),
            .success(arguments: dumpsys, stdout: fixture.dump),
            .success(arguments: focus),
        ])

        try await makeProvider(executor).activateApplication(applicationID)

        #expect(await executor.arguments() == [pidof, dumpsys, focus])
        let invocations = await executor.invocations()
        #expect(invocations.map(\.command.outputLimitBytes) == [
            Self.commandOutputLimit,
            Self.inventoryOutputLimit,
            Self.commandOutputLimit,
        ])
        #expect(invocations.allSatisfy { $0.timeoutNanoseconds == Self.commandTimeout })
    }

    @Test("Activate distinguishes an installed stopped app without inspecting recents")
    func activateStoppedApplication() async {
        let applicationID = "com.example.Stopped"
        let pidof = Self.pidofArguments(applicationID)
        let path = Self.packagePathArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(arguments: pidof, .failure()),
            .success(arguments: path, stdout: Self.installedPackagePath),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).activateApplication(applicationID)
        }

        #expect(error?.code == .applicationNotRunning)
        #expect(await executor.arguments() == [pidof, path])
    }

    @Test("Activate distinguishes an absent package after the stopped-process fast path")
    func activateAbsentApplication() async {
        let applicationID = "com.example.Missing"
        let pidof = Self.pidofArguments(applicationID)
        let path = Self.packagePathArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(arguments: pidof, .failure()),
            .result(arguments: path, .failure()),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).activateApplication(applicationID)
        }

        #expect(error?.code == .applicationNotInstalled)
        #expect(await executor.arguments() == [pidof, path])
    }

    @Test("Activate never focuses a prefix-colliding task; it falls back to the launcher intent")
    func activateIgnoresPrefixCollision() async throws {
        let applicationID = "com.example.Sample"
        let pidof = Self.pidofArguments(applicationID)
        let dumpsys = Self.dumpsysArguments(applicationID)
        let path = Self.packagePathArguments(applicationID)
        let resolve = Self.resolveArguments(applicationID)
        let start = Self.startArguments("com.example.Sample/.MainActivity")
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: pidof, stdout: "987\n"),
            .success(
                arguments: dumpsys,
                stdout: "* Task{aaaa #17 type=standard A=com.example.Sample.beta U=0}\n"
            ),
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: resolve, stdout: "com.example.Sample/.MainActivity\n"),
            .success(arguments: start, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).activateApplication(applicationID)

        #expect(await executor.arguments() == [pidof, dumpsys, path, resolve, start])
    }

    @Test("A running app the activity dump does not list is brought forward by its launcher intent")
    func activateFallsBackWhenDumpHasNoTask() async throws {
        let applicationID = "com.example.Sample"
        let pidof = Self.pidofArguments(applicationID)
        let dumpsys = Self.dumpsysArguments(applicationID)
        let path = Self.packagePathArguments(applicationID)
        let resolve = Self.resolveArguments(applicationID)
        let start = Self.startArguments("com.example.Sample/.MainActivity")
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: pidof, stdout: "4548\n"),
            .success(arguments: dumpsys, stdout: "ACTIVITY MANAGER ACTIVITIES (dumpsys activity activities)\n"),
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: resolve, stdout: "com.example.Sample/.MainActivity\n"),
            .success(arguments: start, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).activateApplication(applicationID)

        #expect(await executor.arguments() == [pidof, dumpsys, path, resolve, start])
    }

    @Test(
        "Install failures carry the package manager's machine code, a reason and a remediation",
        arguments: [
            ("INSTALL_FAILED_VERSION_DOWNGRADE", "version_downgrade", TrailErrorCode.invalidArgument),
            ("INSTALL_FAILED_UPDATE_INCOMPATIBLE", "signature_mismatch", .invalidArgument),
            ("INSTALL_FAILED_INSUFFICIENT_STORAGE", "insufficient_storage", .capabilityUnavailable),
            ("INSTALL_FAILED_NO_MATCHING_ABIS", "no_matching_abis", .invalidArgument),
            ("INSTALL_PARSE_FAILED_NOT_APK", "apk_unparseable", .invalidArgument),
        ]
    )
    func installFailureIsSpecific(adbCode: String, reason: String, code: TrailErrorCode) async throws {
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let executor = ApplicationCommandExecutor(stubs: [
            .result(
                arguments: Self.adb(["install", "--user", "0", "-r", fixture.url.path]),
                .failure(stderr: "adb: failed to install x.apk: Failure [\(adbCode): details]\n")
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).installApplication(at: fixture.url)
        }

        #expect(error?.code == code)
        #expect(error?.details.contains(.init(key: "reason", value: reason)) == true)
        #expect(error?.details.contains(.init(key: "adbCode", value: adbCode)) == true)
        #expect(error?.details.contains { $0.key == "remediation" } == true)
    }

    @Test("Install resolves the package id from the APK so a launch can follow")
    func installReturnsPackageFromAPK() async throws {
        let apk = try AndroidAPKPackageIdentifierTests.writeAPK(
            package: "com.example.fromapk",
            compress: true
        )
        defer { try? FileManager.default.removeItem(at: apk) }
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: Self.adb(["install", "--user", "0", "-r", apk.path]),
                stdout: "Performing Streamed Install\nSuccess\n"
            ),
        ])

        let applicationID = try await makeProvider(executor).installApplication(at: apk)

        #expect(applicationID == "com.example.fromapk")
    }

    @Test("Android install failure is also specific when the APK manifest names the package")
    func installFailureNamesPackage() async throws {
        let apk = try AndroidAPKPackageIdentifierTests.writeAPK(
            package: "com.example.fromapk",
            compress: false
        )
        defer { try? FileManager.default.removeItem(at: apk) }
        let executor = ApplicationCommandExecutor(stubs: [
            .result(
                arguments: Self.adb(["install", "--user", "0", "-r", apk.path]),
                .failure(stderr: "Failure [INSTALL_FAILED_VERSION_DOWNGRADE]\n")
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).installApplication(at: apk)
        }

        #expect(error?.details.contains(.init(key: "applicationId", value: "com.example.fromapk")) == true)
    }

    @Test("Terminate is idempotent for an installed application that is already stopped")
    func terminateIsIdempotent() async throws {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let stop = Self.forceStopArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: stop),
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: stop),
        ])
        let provider = makeProvider(executor)

        try await provider.terminateApplication(applicationID)
        try await provider.terminateApplication(applicationID)

        #expect(await executor.arguments() == [path, stop, path, stop])
    }

    @Test("Terminate maps a silently absent package before force-stop")
    func terminateAbsentApplication() async {
        let applicationID = "com.example.Missing"
        let path = Self.packagePathArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(arguments: path, .failure()),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).terminateApplication(applicationID)
        }

        #expect(error?.code == .applicationNotInstalled)
        #expect(await executor.arguments() == [path])
    }

    @Test("Reset force-stops, clears data with native confirmation, and launches in order")
    func resetsApplication() async throws {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let stop = Self.forceStopArguments(applicationID)
        let clear = Self.clearArguments(applicationID)
        let resolve = Self.resolveArguments(applicationID)
        let start = Self.startArguments("com.example.Sample/.MainActivity")
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: stop),
            .success(arguments: clear, stdout: "Success\n"),
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: resolve, stdout: "com.example.Sample/.MainActivity\n"),
            .success(arguments: start, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).resetApplication(applicationID)

        #expect(await executor.arguments() == [path, stop, clear, path, resolve, start])
        let invocations = await executor.invocations()
        #expect(invocations.allSatisfy {
            $0.timeoutNanoseconds == Self.commandTimeout
                && $0.command.outputLimitBytes == Self.commandOutputLimit
        })
    }

    @Test("Reset short-circuits when data clearing lacks the native Success marker")
    func resetShortCircuitsAfterClearFailure() async {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let stop = Self.forceStopArguments(applicationID)
        let clear = Self.clearArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: path, stdout: Self.installedPackagePath),
            .success(arguments: stop),
            .success(arguments: clear, stdout: "Failed\n"),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).resetApplication(applicationID)
        }

        #expect(error?.code == .capabilityUnavailable)
        #expect(await executor.arguments() == [path, stop, clear])
    }

    @Test("Reset short-circuits on the first failed native operation")
    func resetShortCircuitsOnTerminateFailure() async {
        let applicationID = "com.example.Sample"
        let path = Self.packagePathArguments(applicationID)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(arguments: path, .failure(stderr: "error: device offline")),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).resetApplication(applicationID)
        }

        #expect(error?.code == .hostTransportUnavailable)
        #expect(error?.retryable == true)
        #expect(await executor.arguments() == [path])
    }

    @Test("Open URL delegates an ACTION_VIEW intent with structured argv")
    func opensURL() async throws {
        let url = try #require(URL(string: "sample://profile?id=42"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: arguments, stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).openURL(url)

        let invocation = try #require(await executor.invocations().first)
        #expect(invocation.command.arguments == arguments)
        #expect(invocation.command.outputLimitBytes == Self.commandOutputLimit)
        #expect(invocation.timeoutNanoseconds == Self.commandTimeout)
    }

    @Test(
        "A URL with shell syntax reaches the device shell as one quoted word",
        arguments: [
            "sample://p?a=1&b=2",
            "sample://p?x=1;reboot",
            "sample://p?x=$(id)",
            "sample://p?x=`id`",
            "sample://p?name=it's",
            "sample://p?q=a%20b",
            "sample://p#frag",
            "sample://p?q=a b|c>d",
        ]
    )
    func quotesHostileURL(raw: String) async throws {
        let url = try #require(URL(string: raw.replacingOccurrences(of: " ", with: "%20")))
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: Self.openURLArguments(url), stdout: "Status: ok\n"),
        ])

        try await makeProvider(executor).openURL(url)

        let sent = try #require(await executor.invocations().first).command.arguments
        let word = try #require(sent.last)
        #expect(word == AndroidShell.quote(url.absoluteString))
        // The device shell reads exactly this word back, whatever it holds.
        #expect(try AndroidShellCommandTests.shellRoundTrip(word) == url.absoluteString)
    }

    @Test("An exit-zero Android Error marker is still a native failure")
    func exitZeroErrorMarkerFails() async throws {
        let url = try #require(URL(string: "sample://missing"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: arguments,
                stdout: "Error: Activity not started, unable to resolve Intent\n"
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }

        #expect(error?.code == .capabilityUnavailable)
        #expect(error?.details.contains(.init(key: "operation", value: "open_url")) == true)
    }

    @Test("Activity start requires an exact Status ok confirmation")
    func rejectsUnconfirmedActivityStart() async throws {
        let url = try #require(URL(string: "sample://unconfirmed"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: arguments, stdout: "Starting: Intent { sample://unconfirmed }\n"),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }

        #expect(error?.code == .protocolMismatch)
    }

    @Test("Activity start maps the native Status timeout marker to a retryable timeout")
    func mapsActivityStartTimeout() async throws {
        let url = try #require(URL(string: "sample://timeout"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: arguments, stdout: "Status: timeout\n"),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }

        #expect(error?.code == .timeout)
        #expect(error?.retryable == true)
    }

    @Test("Native failure detection combines stderr with an otherwise successful stdout")
    func combinesNativeOutputStreams() async throws {
        let url = try #require(URL(string: "sample://stderr-error"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .success(
                arguments: arguments,
                stdout: "Status: ok\n",
                stderr: "Error: security policy rejected the intent\n"
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }

        #expect(error?.code == .capabilityUnavailable)
        let nativeError = error?.details.first { $0.key == "nativeError" }?.value
        #expect(nativeError?.contains("security policy") == true)
        #expect(nativeError?.contains("Status: ok") == true)
    }

    @Test("An incremental install, which adb ends with its time and not with Success, is confirmed")
    func installAcceptsIncrementalConfirmation() async throws {
        // What adb prints for an APK with its `.idsig` beside it.
        let stdout = "Serving...\nPerforming Incremental Install\nSuccess\nInstall command complete in 746 ms\n"
        let stderr = "All files should be loaded. Notifying the device.\n"
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let arguments = Self.adb(["install", "--user", "0", "-r", fixture.url.path])
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: arguments, stdout: stdout, stderr: stderr),
        ])

        try await makeProvider(executor).installApplication(at: fixture.url)

        #expect(await executor.arguments() == [arguments])
    }

    @Test("Install reports a failure even when adb exits well and prints more after it", arguments: [
        "Serving...\nPerforming Incremental Install\nFailure [INSTALL_FAILED_INSUFFICIENT_STORAGE]\nInstall command complete in 90 ms\n",
        "Performing Incremental Install\nInstall command complete in 90 ms\n",
    ])
    func installReportsIncrementalFailure(stdout: String) async throws {
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let arguments = Self.adb(["install", "--user", "0", "-r", fixture.url.path])
        let executor = ApplicationCommandExecutor(stubs: [.success(arguments: arguments, stdout: stdout)])

        let error = await captureTrailError {
            try await makeProvider(executor).installApplication(at: fixture.url)
        }

        #expect(error?.code == .capabilityUnavailable)
    }

    @Test("Install rejects success-like text that is not the exact native confirmation")
    func installRejectsFalsePositiveSuccess() async throws {
        let fixture = try TemporaryApplicationArtifact(extension: "apk", kind: .file)
        defer { fixture.remove() }
        let arguments = Self.adb(["install", "--user", "0", "-r", fixture.url.path])
        let executor = ApplicationCommandExecutor(stubs: [
            .success(arguments: arguments, stdout: "Success (cached)\n"),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).installApplication(at: fixture.url)
        }

        #expect(error?.code == .capabilityUnavailable)
    }

    @Test("Native diagnostics are bounded before being exposed")
    func boundsNativeDiagnostics() async throws {
        let url = try #require(URL(string: "sample://failure"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(arguments: arguments, .failure(stderr: String(repeating: "x", count: 5_000))),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }
        let nativeError = error?.details.first { $0.key == "nativeError" }?.value

        #expect(error?.code == .capabilityUnavailable)
        #expect(nativeError?.count == 4_096)
    }

    @Test("ADB transport markers map to retryable host transport failures from either stream")
    func mapsADBTransportMarkers() async throws {
        let fixtures: [(stdout: String, stderr: String)] = [
            ("", "error: device offline\n"),
            ("error: device unauthorized\n", ""),
            ("", "error: no devices/emulators found\n"),
        ]

        for (index, fixture) in fixtures.enumerated() {
            let url = try #require(URL(string: "sample://transport-error/\(index)"))
            let arguments = Self.openURLArguments(url)
            let executor = ApplicationCommandExecutor(stubs: [
                .result(
                    arguments: arguments,
                    .failure(stdout: fixture.stdout, stderr: fixture.stderr)
                ),
            ])

            let error = await captureTrailError {
                try await makeProvider(executor).openURL(url)
            }

            #expect(error?.code == .hostTransportUnavailable)
            #expect(error?.retryable == true)
        }
    }

    @Test("A signaled ADB process with no diagnostics is a retryable transport failure")
    func mapsSignaledCommand() async throws {
        let url = try #require(URL(string: "sample://signaled"))
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            .result(
                arguments: arguments,
                AndroidCommandResult(
                    termination: .signaled(9),
                    standardOutput: "",
                    standardError: ""
                )
            ),
        ])

        let error = await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }

        #expect(error?.code == .hostTransportUnavailable)
        #expect(error?.retryable == true)
    }

    @Test("Executor timeout maps to a retryable typed timeout")
    func mapsExecutorTimeout() async throws {
        let error = await mappedExecutorError(
            .commandError(.timedOut(Self.commandDiagnostic(code: "timed_out")))
        )

        #expect(error?.code == .timeout)
        #expect(error?.retryable == true)
        #expect(error?.details.contains(.init(key: "operation", value: "open_url")) == true)
    }

    @Test("Executor subprocess failure maps to retryable host transport unavailable")
    func mapsSubprocessFailure() async throws {
        let error = await mappedExecutorError(
            .commandError(.subprocessFailed(Self.commandDiagnostic(code: "spawn_failed")))
        )

        #expect(error?.code == .hostTransportUnavailable)
        #expect(error?.retryable == true)
    }

    @Test("Executor cancellation maps to the typed cancelled error")
    func mapsCancellation() async throws {
        let error = await mappedExecutorError(.cancelled)

        #expect(error?.code == .cancelled)
        #expect(error?.retryable == false)
    }

    private func mappedExecutorError(
        _ outcome: ApplicationCommandOutcome
    ) async -> TrailError? {
        let url = URL(string: "sample://executor-error")!
        let arguments = Self.openURLArguments(url)
        let executor = ApplicationCommandExecutor(stubs: [
            ApplicationCommandStub(arguments: arguments, outcome: outcome),
        ])
        return await captureTrailError {
            try await makeProvider(executor).openURL(url)
        }
    }

    private func makeProvider(
        _ executor: ApplicationCommandExecutor,
        iconExecutor: ApplicationIconCommandExecutor = ApplicationIconCommandExecutor()
    ) -> AndroidApplicationProvider {
        AndroidApplicationProvider(
            adbPath: Self.adbPath,
            serial: Self.serial,
            deviceID: Self.cacheDeviceID,
            commandExecutor: executor,
            iconCommandExecutor: iconExecutor
        )
    }

    private func captureTrailError(
        _ operation: () async throws -> Void
    ) async -> TrailError? {
        do {
            try await operation()
            Issue.record("Expected the Android Application operation to fail with TrailError.")
        } catch let error as TrailError {
            return error
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        return nil
    }

    private static func adb(_ arguments: [String]) -> [String] {
        ["-s", serial] + arguments
    }

    private static func packagePathArguments(_ applicationID: String) -> [String] {
        adb(["shell", "pm", "path", "--user", "0", applicationID])
    }

    private static func resolveArguments(_ applicationID: String) -> [String] {
        adb([
            "shell", "cmd", "package", "resolve-activity", "--user", "0", "--components",
            "-a", "android.intent.action.MAIN",
            "-c", "android.intent.category.LAUNCHER",
            applicationID,
        ])
    }

    private static func startArguments(_ component: String) -> [String] {
        adb([
            "shell", "am", "start", "--user", "0", "-W",
            "-a", "android.intent.action.MAIN",
            "-c", "android.intent.category.LAUNCHER",
            "-n", component,
        ])
    }

    private static func forceStopArguments(_ applicationID: String) -> [String] {
        adb(["shell", "am", "force-stop", "--user", "0", applicationID])
    }

    private static func pidofArguments(_ applicationID: String) -> [String] {
        adb(["shell", "pidof", applicationID])
    }

    private static func dumpsysArguments(_ applicationID: String) -> [String] {
        adb(["shell", "dumpsys", "activity", "activities", applicationID])
    }

    private static func focusArguments(_ taskID: String) -> [String] {
        adb(["shell", "am", "task", "focus", taskID])
    }

    private static func clearArguments(_ applicationID: String) -> [String] {
        adb(["shell", "pm", "clear", "--user", "0", applicationID])
    }

    private static func openURLArguments(_ url: URL) -> [String] {
        adb([
            "shell", "am", "start", "--user", "0", "-W",
            "-a", "android.intent.action.VIEW",
            "-d", AndroidShell.quoteUnlessPlain(url.absoluteString),
        ])
    }

    private static func iconMetadataArguments(_ applicationID: String) -> [String] {
        adb(["shell", "content", "query", "--user", "0", "--uri", iconURI(applicationID)])
    }

    private static func iconBinaryArguments(_ applicationID: String) -> [String] {
        adb(["exec-out", "content", "read", "--user", "0", "--uri", iconURI(applicationID)])
    }

    private static let labelsArguments = adb([
        "exec-out", "content", "read", "--user", "0", "--uri", "content://app.vivaz.trail.runner.metadata/application-labels",
    ])

    private static func iconURI(_ applicationID: String) -> String {
        "content://app.vivaz.trail.runner.metadata/application-icons/\(applicationID)"
    }

    private static func iconMetadata(
        versionCode: UInt64,
        lastUpdateTime: UInt64,
        iconResourceID: UInt64 = 2_130_830_001
    ) -> String {
        "Row: 0 versionCode=\(versionCode), lastUpdateTime=\(lastUpdateTime), "
            + "iconResourceID=\(iconResourceID)\n"
    }

    private static func png(suffix: UInt8) -> Data {
        Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, suffix])
    }

    private static func commandDiagnostic(code: String) -> AndroidCommandExecutionDiagnostic {
        AndroidCommandExecutionDiagnostic(
            code: code,
            executable: adbPath,
            message: "Application provider test command failed."
        )
    }

    private static let adbPath = "/sdk/platform-tools/adb"
    // The literal is a valid emulator id; a failure here is a broken fixture.
    private static let cacheDeviceID = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Pixel_6_Pro")
    private static let serial = "emulator-5554"
    private static let runnerApplicationID = "app.vivaz.trail.runner"
    private static let sampleApplicationID = "com.example.Sample"
    private static let commandTimeout: UInt64 = 30_000_000_000
    private static let installTimeout: UInt64 = 180_000_000_000
    private static let commandOutputLimit = 1 * 1_024 * 1_024
    private static let inventoryOutputLimit = 16 * 1_024 * 1_024
    private static let installedPackagePath = "package:/data/app/~~HASH/base.apk\n"
    private static let queryActivitiesArguments = adb([
        "shell", "cmd", "package", "query-activities", "--user", "0", "--components",
        "-a", "android.intent.action.MAIN",
        "-c", "android.intent.category.LAUNCHER",
    ])
    private static let thirdPartyArguments = adb([
        "shell", "pm", "list", "packages", "--user", "0", "-3",
    ])

    private static func versionsArguments(_ applicationIDs: [String]) -> [String] {
        adb([
            "shell",
            "for p in \(applicationIDs.joined(separator: " ")); do echo \"PKG $p\";"
                + " dumpsys package $p 2>/dev/null | grep -E -m2 \"versionCode=|versionName=\"; done",
        ])
    }
}

private struct TaskFixture: Sendable, CustomTestStringConvertible {
    let taskID: String
    let dump: String
    let testDescription: String

    static let fixtures = [
        Self(
            taskID: "442",
            dump: """
            * Task{111111 #441 type=standard A=10181:com.trail.sample.nativeandroid.beta U=0}
            * Task{9cb90f1 #442 type=standard A=10181:com.trail.sample.nativeandroid U=0}
            """,
            testDescription: "numeric UID package affinity"
        ),
        Self(
            taskID: "57",
            dump: "* Task{abcdef #57 type=standard I=com.trail.sample.nativeandroid/.MainActivity U=0}\n",
            testDescription: "base intent component"
        ),
    ]
}

private struct ApplicationCommandInvocation: Sendable, Hashable {
    let command: AndroidCommand
    let timeoutNanoseconds: UInt64
}

private enum ApplicationCommandOutcome: Sendable {
    case result(AndroidCommandResult)
    case commandError(AndroidCommandExecutionError)
    case cancelled
}

private struct ApplicationCommandStub: Sendable {
    let arguments: [String]
    let outcome: ApplicationCommandOutcome

    static func success(
        arguments: [String],
        stdout: String = "",
        stderr: String = ""
    ) -> Self {
        Self(
            arguments: arguments,
            outcome: .result(.success(stdout: stdout, stderr: stderr))
        )
    }

    static func result(
        arguments: [String],
        _ result: AndroidCommandResult
    ) -> Self {
        Self(arguments: arguments, outcome: .result(result))
    }
}

private actor ApplicationCommandExecutor: AndroidCommandExecuting {
    private var stubs: [String: [ApplicationCommandOutcome]]
    private var observedInvocations: [ApplicationCommandInvocation] = []
    /// `am get-current-user` asks: answered here, kept out of the stubs and the invocations.
    private(set) var userQueryCount = 0
    private let currentUser: String

    init(stubs: [ApplicationCommandStub], currentUser: String = "0\n") {
        self.currentUser = currentUser
        var keyed: [String: [ApplicationCommandOutcome]] = [:]
        for stub in stubs {
            keyed[Self.key(stub.arguments), default: []].append(stub.outcome)
        }
        self.stubs = keyed
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidCommandResult {
        if command.arguments.suffix(2) == ["am", "get-current-user"] {
            userQueryCount += 1
            return .success(stdout: currentUser)
        }
        observedInvocations.append(
            ApplicationCommandInvocation(
                command: command,
                timeoutNanoseconds: timeoutNanoseconds
            )
        )
        let key = Self.key(command.arguments)
        guard var outcomes = stubs[key], !outcomes.isEmpty else {
            throw ApplicationProviderTestError.unexpectedCommand(command.arguments)
        }
        let outcome = outcomes.removeFirst()
        stubs[key] = outcomes
        switch outcome {
        case let .result(result):
            return result
        case let .commandError(error):
            throw error
        case .cancelled:
            throw CancellationError()
        }
    }

    func invocations() -> [ApplicationCommandInvocation] {
        observedInvocations
    }

    func arguments() -> [[String]] {
        observedInvocations.map(\.command.arguments)
    }

    private static func key(_ arguments: [String]) -> String {
        arguments.joined(separator: "\u{1f}")
    }
}

private enum ApplicationProviderTestError: Error, Sendable {
    case unexpectedCommand([String])
}

private struct ApplicationIconCommandInvocation: Sendable, Hashable {
    let command: AndroidScreenshotCommand
    let timeoutNanoseconds: UInt64
}

private enum ApplicationIconCommandOutcome: Sendable {
    case result(AndroidScreenshotCommandResult)
    case commandError(AndroidScreenshotCommandExecutionError)
    case cancelled
}

private actor ApplicationIconCommandExecutor: AndroidScreenshotCommandExecuting {
    private var outcomes: [ApplicationIconCommandOutcome]
    private var observedInvocations: [ApplicationIconCommandInvocation] = []

    init(outcomes: [ApplicationIconCommandOutcome] = []) {
        self.outcomes = outcomes
    }

    func run(
        _ command: AndroidScreenshotCommand,
        timeoutNanoseconds: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        observedInvocations.append(
            ApplicationIconCommandInvocation(
                command: command,
                timeoutNanoseconds: timeoutNanoseconds
            )
        )
        guard !outcomes.isEmpty else {
            throw ApplicationProviderTestError.unexpectedCommand(command.arguments)
        }
        switch outcomes.removeFirst() {
        case let .result(result): return result
        case let .commandError(error): throw error
        case .cancelled: throw CancellationError()
        }
    }

    func invocations() -> [ApplicationIconCommandInvocation] {
        observedInvocations
    }
}

private extension AndroidScreenshotCommandResult {
    static func success(stdout: Data, stderr: Data = Data()) -> Self {
        Self(
            termination: .exited(0),
            standardOutput: stdout,
            standardError: stderr
        )
    }
}

private extension AndroidCommandResult {
    static func success(stdout: String = "", stderr: String = "") -> Self {
        Self(
            termination: .exited(0),
            standardOutput: stdout,
            standardError: stderr
        )
    }

    static func failure(stdout: String = "", stderr: String = "") -> Self {
        Self(
            termination: .exited(1),
            standardOutput: stdout,
            standardError: stderr
        )
    }
}

private struct TemporaryApplicationArtifact {
    enum Kind {
        case file
        case directory
    }

    let url: URL

    init(extension pathExtension: String, kind: Kind) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-android-application-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        url = root.appendingPathComponent("Sample.\(pathExtension)")
        switch kind {
        case .file:
            try Data("fixture".utf8).write(to: url, options: .withoutOverwriting)
        case .directory:
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
