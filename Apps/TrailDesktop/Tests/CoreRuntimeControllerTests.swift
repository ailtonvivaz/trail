import AppKit
import Foundation
import Observation
import Testing
import TrailClient
import TrailMirror
@testable import TrailDesktop
import TrailMedia

@Suite("Desktop core runtime controllers")
struct CoreRuntimeControllerTests {
    @MainActor
    @Test("A daemon that times out is retried on a visible schedule until it answers")
    func bootstrapTimeoutRetriesUntilConnected() async {
        let service = CoreRuntimeServiceSpy()
        // Only the bootstrap counts: a started device would open on its own and its stream
        // calls ensureDaemon too.
        await service.setDevices(CoreRuntimeServiceSpy.stoppedDevices)
        await service.failNextEnsures(count: 2, with: TrailClientError(
            code: .timeout,
            message: "The daemon lifecycle deadline expired."
        ))
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )

        state.start()

        #expect(await eventually { state.catalogState == .loaded })
        #expect(await service.ensureDaemonCallCount() == 3)
        #expect(state.presentedError == nil)
        state.stop()
    }

    @MainActor
    @Test("The reader's shortcut opens its tool only while the inspector is closed")
    func readerShortcutOpensToolWithInspectorClosed() async throws {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )
        let wasShown = state.isInspectorShown
        defer { state.isInspectorShown = wasShown }
        var selections = 0
        state.selectScreenReaderTool = { selections += 1 }
        state.start()
        #expect(await eventually { state.workspace != nil })
        let workspace = try #require(state.workspace)

        state.isInspectorShown = true
        workspace.onScreenReaderShortcutTurnsOn()
        #expect(selections == 0)

        state.isInspectorShown = false
        workspace.onScreenReaderShortcutTurnsOn()
        #expect(selections == 1)
        #expect(state.isInspectorShown)
        state.stop()
    }

    @MainActor
    @Test("A reader shortcut that fails shows an alert, except when its device went away")
    func readerShortcutFailureAlert() {
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: CoreRuntimeServiceSpy()
        )

        workspace.screenReader.onHiddenError?(.map(TrailClientError(code: .deviceNotReady, message: "Not started")))
        #expect(workspace.presentedError == nil)

        let timeout = PresentationError.map(TrailClientError(code: .timeout, message: "Timed out"))
        workspace.screenReader.onHiddenError?(timeout)
        #expect(workspace.presentedError == timeout)
    }

    @MainActor
    @Test("Closing setup releases the workspace before an idle-only request and never forces a busy daemon to stop",
          arguments: [false, true])
    func closeOnboardingRetiresOnlyIdleDaemon(busy: Bool) async throws {
        let service = CoreRuntimeServiceSpy()
        if busy {
            await service.failShutdown(with: TrailClientError(
                code: .daemonUnavailable, message: "Busy", details: [.init(key: "reason", value: "daemon_busy")]
            ))
        }
        let state = DesktopAppState(service: service)
        state.start()
        #expect(await eventually { state.workspace?.isReady == true })
        let workspace = try #require(state.workspace)
        await workspace.logs.setTarget(applicationID: "app.fixture")
        #expect(await eventually { await service.logFollowCallCount() == 1 })
        let ensures = await service.ensureDaemonCallCount()

        await state.quitDuringOnboarding()

        #expect(state.isQuittingTrail)
        #expect(state.workspace == nil)
        #expect(await service.retirementBootIDs == ["desktop-tests"])
        #expect(await service.observationsClosedAtRetirement)
        #expect(await service.logCloseCountAtRetirement == 1)
        #expect(await service.shutdownDaemonCalls().isEmpty)
        #expect(await service.stopDeviceCallCount() == 0)
        state.operability.onDaemonConnectionLost?()
        await Task.yield()
        #expect(await service.ensureDaemonCallCount() == ensures)
    }

    @MainActor
    @Test("Closing setup before connecting never tries to start or stop a daemon")
    func closeOnboardingBeforeConnecting() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)
        await state.quitDuringOnboarding()
        #expect(state.isQuittingTrail)
        #expect(await service.observationsClosed)
        #expect(await service.retirementBootIDs.isEmpty)
        #expect(await service.shutdownDaemonCalls().isEmpty)
        #expect(await service.ensureDaemonCallCount() == 0)
    }

    @MainActor
    @Test("Quit Trail releases the workspaces, shuts the daemon down and nothing reconnects")
    func quitTrailShutsDownWithoutReconnecting() async throws {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )
        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        // The window opens on the first started device; its mirror asks for the daemon once as it
        // starts. Count after that, so the check below sees only what quitting causes.
        #expect(await eventually { state.workspace?.isReady == true })
        let ensures = await service.ensureDaemonCallCount()

        try await state.quitTrail(shuttingDownDevices: true)

        #expect(state.isQuittingTrail)
        #expect(await service.shutdownDaemonCalls() == [true])
        #expect(await service.observationsClosed == false)
        #expect(await service.retirementBootIDs.isEmpty)
        // The lost connection the shutdown causes reconnects nothing while Trail quits.
        state.operability.onDaemonConnectionLost?()
        // A reconnect would run in a Task; give it the chance before counting.
        for _ in 0..<50 { await Task.yield() }
        #expect(await service.ensureDaemonCallCount() == ensures)
        state.stop()
    }

    @MainActor
    @Test("A device that fails to shut down keeps the app, names the device and can quit without shutting devices")
    func quitTrailFailureNamesTheDevice() async throws {
        let service = CoreRuntimeServiceSpy()
        let failure = TrailClientError(
            code: .hostTransportUnavailable,
            message: "These devices did not shut down.",
            details: [.init(key: "failedDevice", value: "Pixel 9"), .init(key: "failedDeviceId", value: "android:pixel9")]
        )
        await service.failShutdown(with: failure, afterReporting: ["Pixel 9"])
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )
        state.start()
        #expect(await eventually { state.catalogState == .loaded })

        do {
            try await state.quitTrail(shuttingDownDevices: true)
            Issue.record("The shutdown failure must reach the caller")
        } catch {
            #expect(TrailMenuBar.failedDeviceNames(error) == ["Pixel 9"])
        }
        #expect(!state.isQuittingTrail)
        #expect(state.devicesShuttingDownToQuit.isEmpty)
        state.stop()
    }

    @MainActor
    @Test("A daemon that answers health but times out listing devices is retried, not reported")
    func catalogTimeoutDuringBootstrapRetries() async {
        let service = CoreRuntimeServiceSpy()
        // Only the bootstrap counts: a started device would open on its own and its stream
        // calls ensureDaemon too.
        await service.setDevices(CoreRuntimeServiceSpy.stoppedDevices)
        await service.failNextCatalogs(count: 1, with: TrailClientError(
            code: .timeout,
            message: "The operation timed out."
        ))
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )

        state.start()

        #expect(await eventually { state.catalogState == .loaded })
        #expect(await service.ensureDaemonCallCount() == 2)
        #expect(state.presentedError == nil)
        state.stop()
    }

    @MainActor
    @Test("A scheduled retry is shown and the person can retry right away")
    func scheduledRetryIsVisibleAndSkippable() async {
        let service = CoreRuntimeServiceSpy()
        // Only the bootstrap counts: a started device would open on its own and its stream
        // calls ensureDaemon too.
        await service.setDevices(CoreRuntimeServiceSpy.stoppedDevices)
        await service.failNextEnsures(count: 1, with: TrailClientError(
            code: .timeout,
            message: "The daemon lifecycle deadline expired."
        ))
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.seconds(600)])
        )

        state.start()

        #expect(await eventually {
            if case let .retrying(retry) = state.operability.phase {
                return retry.attempt == 1 && retry.error.kind == .timeout
            }
            return false
        })
        #expect(state.presentedError == nil)

        state.performOperabilityAction(.retryBootstrap)

        #expect(await eventually { state.catalogState == .loaded })
        #expect(await service.ensureDaemonCallCount() == 2)
        state.stop()
    }

    @MainActor
    @Test("A retried bootstrap still opens the first started device")
    func retriedBootstrapOpensFirstStartedDevice() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextEnsures(count: 1, with: TrailClientError(
            code: .timeout,
            message: "The daemon lifecycle deadline expired."
        ))
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )

        state.start()

        #expect(await eventually {
            state.workspace?.device.id == "ios:first" && state.workspace?.isReady == true
        })
        #expect(state.selectedDeviceID == "ios:first")
        // The failed ensure and the retry's. The stream waits for a visible mirror surface
        // (none in a test), so it never calls ensureDaemon.
        #expect(await eventually { await service.ensureDaemonCallCount() == 2 })
        #expect(state.presentedError == nil)
        state.stop()
    }

    @MainActor
    @Test("A bootstrap failure that cannot heal by waiting is reported, not retried")
    func nonRetryableBootstrapFailureIsReported() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextEnsures(count: 1, with: TrailClientError(
            code: .daemonUnavailable,
            message: "The traild executable could not be found or is not executable."
        ))
        let state = DesktopAppState(
            service: service,
            bootstrapRetryPolicy: DesktopBootstrapRetryPolicy(delays: [.zero])
        )

        state.start()

        #expect(await eventually {
            if case .failed = state.operability.phase { return true }
            return false
        })
        #expect(state.presentedError?.technicalCode == "daemon_unavailable")
        #expect(await service.ensureDaemonCallCount() == 1)
        state.stop()
    }

    @MainActor
    @Test("A device started outside the Desktop shows as on without a refresh")
    func pushedCatalogStartsTheShownDevice() async {
        let service = CoreRuntimeServiceSpy()
        await service.setDevices([CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped)])
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        // A stopped device is never picked on its own; the person selects it.
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.state == .stopped })
        #expect(await eventually { await service.deviceCatalogObservationCount() == 1 })
        let listings = await service.deviceCatalogCallCount()

        await service.pushDevices([CoreRuntimeServiceSpy.device(id: "ios:first")])

        #expect(await eventually { state.workspace?.isReady == true })
        #expect(state.devices.map(\.state) == [.started])
        #expect(await service.deviceCatalogCallCount() == listings)
        // Booted elsewhere: it waits for the boot through the power-on path, like Ligar.
        #expect(await service.startDeviceCallCount() == 1)
        state.stop()
    }

    @MainActor
    @Test("A catalog observation that ended is reopened by the next bootstrap")
    func endedCatalogObservationReopens() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        #expect(await eventually { await service.deviceCatalogObservationCount() == 1 })
        // The crash observation of this fake ends at once; it must not keep the catalog task's
        // slot taken after the catalog stream ended too.
        await service.endCatalogObservation()
        // Lets the ended catalog task clear its slot.
        for _ in 0..<50 { await Task.yield() }

        state.retryBootstrap()
        #expect(await eventually { await service.deviceCatalogObservationCount() == 2 })
        state.stop()
    }

    @MainActor
    @Test("The latest device selection owns the workspace")
    func latestSelectionWins() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })

        state.selectDevice("ios:first")
        state.selectDevice("ios:second")

        #expect(await eventually { state.workspace?.device.id == "ios:second" })
        #expect(state.selectedDeviceID == "ios:second")
        state.stop()
    }

    @MainActor
    @Test("Switching away from a pending watch requests the selected device's video before the old reply",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func switchFromPendingWatch(takeOver: Bool) async throws {
        // Regression test for https://github.com/ailtonvivaz/trail/issues/93
        var held = Self.physical()
        held.holder = TrailDeviceHolder(
            processID: 101,
            dataHome: "/Users/dev/trail-a",
            executable: "/Users/dev/trail-a/traild",
            buildIdentity: "dev-a",
            sinceMilliseconds: 1_000
        )
        held.reportedDisplayState = .inUseByOtherTrail
        let available = Self.physical("android-device:second", platform: .android, usage: Self.usage(.inUse))
        let service = CoreRuntimeServiceSpy()
        await service.setDevices([held, available])
        let state = DesktopAppState(service: service)
        state.applyLaunchDeviceSelection(held.id)
        state.start()
        defer { state.stop() }
        for await watching in Observations({ state.workspace?.watchStream != nil }) where watching { break }
        let previous = try #require(state.workspace)
        let watch = try #require(previous.watchStream)
        let started = await service.holdNextWatch()
        watch.updateVisibility(of: UUID(), hidden: nil)
        for await _ in started { break }
        if takeOver {
            previous.perform(.surface(.takeOver))
            for await closed in Observations({ watch.state == .closed }) where closed { break }
            #expect(previous.isTakingOver)
        }

        state.selectDevice(available.id)
        let availableID = available.id
        for await ready in Observations({
            state.workspace?.device.id == availableID && state.workspace?.isReady == true
        }) where ready { break }
        let selected = state.workspace
        selected?.stream.updateVisibility(of: UUID(), hidden: nil)
        #expect(await service.firstScreenStreamDeviceID() == availableID)
        #expect(watch.state == .closed)
        await service.releaseWatch()
        await watch.stop()
        for await finished in Observations({ !previous.isTakingOver }) where finished { break }
        #expect(await service.takeOverCalls == 0)
        #expect(previous.watchStream == nil)
        #expect(state.workspace === selected)
        #expect(state.workspace?.isReady == true)
        #expect(await service.watchStreamOpens == [held.id])
    }

    @MainActor
    @Test("A detached device keeps its one workspace while the selection moves on")
    func detachedWorkspaceOutlivesSelection() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.isReady == true })
        guard let first = state.workspace else {
            Issue.record("The first workspace was not created")
            return
        }

        state.detachDevice("ios:first")
        // The window takes the running workspace: no second Session for the same device.
        #expect(state.detachedWorkspaces["ios:first"] === first)
        #expect(state.detachedDeviceIDs == ["ios:first"])

        state.selectDevice("ios:second")
        #expect(await eventually { state.workspace?.device.id == "ios:second" })
        #expect(state.detachedWorkspaces["ios:first"] === first)
        #expect(first.isReady)

        // Selecting it again gives the inspector the same workspace back.
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace === first })
        state.stop()
    }

    @MainActor
    @Test("Going back stops a detached workspace only when the main window does not show it")
    func attachingStopsOnlyAnUnshownWorkspace() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        // The first started device opened on its own; wait for the selection to move.
        state.selectDevice("ios:second")
        #expect(await eventually {
            state.workspace?.device.id == "ios:second" && state.workspace?.isReady == true
        })

        // Detaching a device that is not selected starts its own workspace.
        state.detachDevice("ios:first")
        guard let first = state.detachedWorkspaces["ios:first"] else {
            Issue.record("The detached workspace was not created")
            return
        }
        #expect(first !== state.workspace)
        #expect(await eventually { first.isReady })

        state.attachDevice("ios:first")
        #expect(state.detachedWorkspaces.isEmpty)
        #expect(await eventually { first.state == .idle })
        #expect(state.workspace?.device.id == "ios:second")
        #expect(state.workspace?.isReady == true)

        // The selected device going back keeps running in the main window.
        guard let second = state.workspace else { return }
        state.detachDevice("ios:second")
        state.attachDevice("ios:second")
        #expect(state.workspace === second)
        #expect(second.isReady)
        state.stop()
    }

    @MainActor
    @Test("A new daemon boot rebuilds the selected workspace without clearing selection")
    func daemonBootChangeRebuildsWorkspace() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.isReady == true })
        guard let firstWorkspace = state.workspace else {
            Issue.record("The first workspace was not created")
            return
        }
        // Only the bootstrap's ensure before the baseline: with no visible mirror surface
        // the stream stays closed.
        #expect(await eventually { await service.ensureDaemonCallCount() == 1 })
        let initialEnsureCount = await service.ensureDaemonCallCount()

        await service.setDaemonBootID("desktop-tests-restarted")
        state.recoverRuntimeIfNeeded(
            for: DesktopDaemonIdentity(
                bootID: "desktop-tests-restarted",
                processID: 84,
                baseURL: URL(string: "http://127.0.0.1:42701")!,
                protocolVersion: "0.1"
            ),
            deviceID: "ios:first"
        )

        var presentedNoWorkspace = false
        #expect(await eventually {
            guard let workspace = state.workspace else {
                presentedNoWorkspace = true
                return false
            }
            let ensureCount = await service.ensureDaemonCallCount()
            return workspace !== firstWorkspace
                && workspace.device.id == "ios:first"
                && workspace.isReady
                && state.selectedDeviceID == "ios:first"
                && ensureCount > initialEnsureCount
        })
        // The device shell never leaves the canvas while the workspace is rebuilt.
        #expect(!presentedNoWorkspace)
        state.stop()
    }

    @MainActor
    @Test("A command recovers through the finite client contract while the stream reconnects")
    func commandRecoversWhileStreamReconnects() async throws {
        let service = CoreRuntimeServiceSpy()
        var observedBootID: String?
        let stream = ScreenStreamController(
            deviceID: "ios:first",
            service: service,
            onDaemonIdentityObserved: { daemon in
                observedBootID = daemon.bootID
            }
        )

        try await stream.sendCommand(.home)

        #expect(await service.inputCallKinds() == ["home"])
        #expect(await service.ensureDaemonCallCount() == 1)
        #expect(observedBootID == "desktop-tests")
    }

    @MainActor
    @Test("A workspace admits only one finite input operation at a time")
    func serializesInputAdmission() async {
        let service = CoreRuntimeServiceSpy()
        await service.blockNextScreenshot()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })

        workspace.captureScreenshot()
        #expect(await eventually { await service.screenshotCallCount() == 1 })
        #expect(!workspace.acceptsInput)

        workspace.captureScreenshot()
        await Task.yield()
        #expect(await service.screenshotCallCount() == 1)

        await service.resumeScreenshot()
        #expect(await eventually { workspace.acceptsInput })

        workspace.captureScreenshot()
        #expect(await eventually { await service.screenshotCallCount() == 2 })
        await workspace.stop()
    }

    @MainActor
    @Test("A turn made outside the Desktop shows from the screenGeometry topic, without a read")
    func geometryFollowsTopic() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        #expect(workspace.geometry?.orientation == "portrait")
        let reads = await service.screenInfoCallCount()

        await service.publishGeometry(MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 844,
            viewportHeight: 390,
            pixelWidth: 2_532,
            pixelHeight: 1_170,
            scale: 3,
            orientation: "landscape",
            physicalOrientation: "landscapeLeft",
            isFoldable: false
        ))
        #expect(await eventually { workspace.geometry?.orientation == "landscape" })
        #expect(workspace.geometry?.physicalOrientation == "landscapeLeft")
        #expect(await service.screenInfoCallCount() == reads)
        await workspace.stop()
    }

    @MainActor
    @Test("A page scan blocks only this mirror’s screenshots and never resizes it")
    func pageScanAvailability() async throws {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: CoreRuntimeServiceSpy.device(id: "ios:first"), service: service)
        workspace.start()
        #expect(await eventually { workspace.canTakeScreenshot })
        let original = workspace.geometry
        var saved: DesktopScreenshot?
        workspace.onScreenshotCaptured = { saved = $0 }
        await service.blockNextScreenshot()
        workspace.captureScreenshot(fullPage: true)
        #expect(await eventually { await service.screenshotCallCount() == 1 })
        #expect(workspace.scannedPages == 0)
        #expect(!workspace.canTakeScreenshot)
        workspace.captureScreenshot()
        workspace.captureScreenshot(askingWhere: true)
        workspace.captureScreenshot(fullPage: true)
        await service.resumeScreenshot()
        #expect(await eventually { workspace.canTakeScreenshot })
        #expect(await service.screenshotCallCount() == 1)
        let capture = try #require(saved?.capture)
        #expect(capture.image?.pageCount == 3)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let gallery = CaptureLibrary(service: nil)
        let data = Data([0, 1, 2])
        gallery.added(capture, png: data, pasteboard: board)
        #expect(board.data(forType: .png) == data)
        #expect(gallery.canvasToast(deviceID: "ios:first") == nil)
        #expect(gallery.canvasToast(deviceID: "ios:first", page: true)?.action != nil)
        #expect(workspace.geometry == original)
        #expect(workspace.screenshotExportRequest == nil)
        #expect(workspace.scannedPages == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("Screenshot capture asking where immediately creates a new export request")
    func screenshotCaptureCreatesMonotonicExportRequests() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })

        workspace.captureScreenshot(askingWhere: true)
        #expect(await eventually { workspace.screenshotExportRequest?.revision == 1 })
        let first = workspace.screenshotExportRequest
        #expect(workspace.screenshotExportState == .awaitingDestination(revision: 1))

        workspace.cancelScreenshotExport()
        #expect(workspace.screenshotExportRequest == nil)
        #expect(workspace.screenshotExportState == .idle)
        workspace.captureScreenshot(askingWhere: true)
        #expect(await eventually { workspace.screenshotExportRequest?.revision == 2 })
        let second = workspace.screenshotExportRequest

        #expect(first?.document == second?.document)
        #expect(first?.id != second?.id)
        #expect(workspace.screenshotExportState == .awaitingDestination(revision: 2))

        let destination = URL(fileURLWithPath: "/tmp/trail-screenshot.png")
        workspace.screenshotExportSucceeded(at: destination)
        #expect(workspace.screenshotExportRequest == nil)
        #expect(workspace.screenshotExportState == .succeeded(destination))
        workspace.dismissScreenshotExportFeedback()
        #expect(workspace.screenshotExportState == .idle)
        await workspace.stop()
    }

    @MainActor
    @Test("Screenshot capture and export failures remain non-blocking typed state")
    func screenshotFailuresRemainInOverlayState() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextScreenshot()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        workspace.captureScreenshot()

        #expect(await eventually {
            if case .failed = workspace.screenshotExportState { return true }
            return false
        })
        guard case let .failed(captureError) = workspace.screenshotExportState else {
            Issue.record("Expected a typed screenshot capture failure")
            return
        }
        #expect(captureError.localizationKey.key == "error.unexpected")
        #expect(workspace.presentedError == nil)

        workspace.screenshotExportFailed(ScreenshotDocumentError.missingFileContents)
        guard case let .failed(exportError) = workspace.screenshotExportState else {
            Issue.record("Expected a typed screenshot export failure")
            return
        }
        #expect(exportError.localizationKey.key == "screenshot.error.invalid_document")
        #expect(exportError.technicalCode == "screenshot_document_missing_file_contents")
        #expect(workspace.presentedError == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("The screenshot command saves straight to the Captures library")
    func screenshotCommandUsesWorkspaceFlow() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.isReady == true })

        TrailDesktopCommands.captureScreenshot(in: state)

        #expect(await eventually { state.captures.images.count == 1 })
        #expect(state.captures.toast?.capture?.deviceID == "ios:first")
        #expect(state.workspace?.screenshotExportRequest == nil)
        #expect(await service.screenshotCallCount() == 1)
        state.stop()
    }

    @MainActor
    @Test("Input is ignored until the selected device is ready")
    func rejectsInputBeforeReadiness() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:stopped", state: .stopped),
            service: service
        )

        workspace.start()
        workspace.home()
        await Task.yield()

        #expect(workspace.state == .stopped)
        #expect(await service.screenshotCallCount() == 0)
        await workspace.stop()
    }

    @MainActor
    @Test("A workspace automatically retries a transient session probe failure")
    func retriesTransientSessionProbeFailure() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextProbes(1)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service,
            probeRetryPolicy: .immediate
        )

        workspace.start()

        #expect(await eventually { workspace.isReady })
        #expect(await service.probeCallCount() == 2)
        #expect(workspace.presentedError == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("A locked device shows its lock screen and takes input, and inspection reloads once unlocked")
    func lockedDeviceIsUsableUntilUnlocked() async {
        let service = CoreRuntimeServiceSpy()
        await service.reportLockedProbes(3)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "android:locked"),
            service: service,
            probeRetryPolicy: .immediate
        )

        workspace.start()

        // Ready while locked: the mirror streams and takes the user's input to unlock it, with
        // no notice over it.
        #expect(await eventually { workspace.isReady })
        #expect(workspace.acceptsInput)
        #expect(workspace.showsLiveScreen)
        #expect(workspace.presentedError == nil)
        #expect(await service.screenStreamOpenCount() >= 1)
        #expect(workspace.inspectionEpoch == 0)

        // The user unlocks it: inspection loads again on its own, no retry from the user.
        #expect(await eventually { workspace.inspectionEpoch == 1 })
        if case let .ready(probe) = workspace.state {
            #expect(probe.deviceLock == .unlocked)
        } else {
            Issue.record("The unlocked workspace should stay ready.")
        }
        #expect(await service.probeCallCount() == 4)
        // Followed once: no more probes after the unlock.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await service.probeCallCount() == 4)
        await workspace.stop()
    }

    @MainActor
    @Test("Inspection that needs the unlocked device says to unlock it")
    func lockedErrorsAskForTheUnlock() {
        let mapped = PresentationError.map(TrailClientError(
            code: .deviceNotReady,
            message: "The device is locked.",
            retryable: true,
            details: [.init(key: "reason", value: "device_locked")]
        ))
        #expect(mapped.localizationKey.key == "error.device_locked_until_unlock")
        #expect(mapped.retryable)
    }

    @MainActor
    @Test("An Emulator opened outside Trail asks to be reopened with Trail, not retried")
    func untokenedEmulatorAsksForTrailBoot() {
        let mapped = PresentationError.map(TrailClientError(
            code: .capabilityUnavailable,
            message: "The Android Emulator was not started by Trail.",
            retryable: false,
            details: [.init(key: "reason", value: "emulator_control_token_unavailable")]
        ))
        #expect(mapped.localizationKey.key == "error.emulator_not_started_by_trail")
        #expect(mapped.needsTrailBoot)
        #expect(!PresentationError.map(TrailClientError(
            code: .capabilityUnavailable, message: "x", retryable: false
        )).needsTrailBoot)
    }

    @MainActor
    @Test("The live screen opens before input readiness and survives an input failure")
    func streamsBeforeInputReadiness() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextProbes(3)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service,
            probeRetryPolicy: .immediate
        )

        workspace.start()

        #expect(await eventually {
            if case .inputUnavailable = workspace.state { return true }
            return false
        })
        #expect(await service.screenStreamOpenCount() >= 1)
        #expect(workspace.showsLiveScreen)
        #expect(!workspace.acceptsInput)
        // The Session is up, so the app pill works without input.
        #expect(workspace.acceptsApplicationActions)
        #expect(workspace.presentedError == nil)
        #expect(workspace.stream.state != .closed)

        workspace.retry()

        #expect(await eventually { workspace.isReady })
        #expect(workspace.stream.state != .closed)
        await workspace.stop()
    }

    @MainActor
    @Test("A device turned off elsewhere turns the controls off at once")
    func externalShutdownDisablesControlsImmediately() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        #expect(workspace.acceptsApplicationActions)

        workspace.updateDevice(CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped))

        #expect(workspace.state == .stopping)
        #expect(!workspace.acceptsInput)
        #expect(!workspace.acceptsApplicationActions)
        #expect(await eventually { workspace.state == .stopped })
        await workspace.stop()
    }

    @MainActor
    @Test("A device shutting down elsewhere goes through stopping to off, never to starting")
    func externalShutdownThroughTransitioningLandsStopped() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })

        workspace.updateDevice(CoreRuntimeServiceSpy.device(id: "ios:first", state: .transitioning))
        #expect(workspace.state == .stopping)
        #expect(await eventually { workspace.state == .stopping })

        workspace.updateDevice(CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped))
        #expect(await eventually { workspace.state == .stopped })
        #expect(await service.startDeviceCallCount() == 0)
        await workspace.stop()
    }

    @MainActor
    @Test("Interactive controls share the stream while physical keys use finite actions")
    func dispatchesDeviceWideControlsAndPhysicalKeys() async {
        let service = CoreRuntimeServiceSpy()
        let screenCommands = ScreenCommandSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service,
            screenCommandSender: screenCommands
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })

        workspace.appSwitcher()
        #expect(await eventually { screenCommands.commands == [.appSwitcher] })
        #expect(await eventually { workspace.acceptsInput })

        workspace.shake()
        #expect(await eventually {
            screenCommands.commands == [.appSwitcher, .shake]
        })
        #expect(await eventually { workspace.acceptsInput })

        for key in InputKey.allCases {
            workspace.pressKey(key)
            #expect(await eventually {
                let calls = await service.inputCallKinds()
                return calls.last == "key:\(key.rawValue)" && workspace.acceptsInput
            })
        }

        #expect(await service.inputCallKinds() == [
            "key:return",
            "key:deleteBackward",
            "key:tab",
            "key:escape",
            "key:space",
            "key:arrowUp",
            "key:arrowDown",
            "key:arrowLeft",
            "key:arrowRight",
        ])
        await workspace.stop()
    }

    @MainActor
    @Test("Starting a selected device reconciles its sidebar catalog state")
    func startedDeviceReconcilesCatalog() async {
        let service = CoreRuntimeServiceSpy()
        await service.setDevices([
            CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped),
            CoreRuntimeServiceSpy.device(id: "ios:second"),
        ])
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.state == .stopped })

        state.workspace?.startDevice()

        #expect(await eventually {
            state.workspace?.isReady == true
                && state.devices.first(where: { $0.id == "ios:first" })?.state == .started
        })
        state.stop()
    }

    @MainActor
    @Test("Device shutdown is confirmed, quiesces local owners, and preserves selection")
    func deviceShutdownQuiescesWorkspaceAndReconcilesCatalog() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually { state.workspace?.isReady == true })
        guard let workspace = state.workspace else {
            Issue.record("Expected a selected workspace")
            return
        }
        await workspace.logs.setTarget(applicationID: "app.fixture")
        #expect(await eventually { await service.logFollowCallCount() == 1 })

        workspace.requestDeviceStopConfirmation()
        #expect(workspace.stopDeviceConfirmationRequested)
        #expect(await service.stopDeviceCallCount() == 0)

        workspace.confirmDeviceStop()

        #expect(await eventually {
            workspace.state == .stopped
                && state.devices.first(where: { $0.id == "ios:first" })?.state == .stopped
        })
        #expect(state.selectedDeviceID == "ios:first")
        #expect(await service.stopDeviceCallCount() == 1)
        #expect(await service.logFollowCloseCountAtStop() == 1)
        state.stop()
    }

    @MainActor
    @Test("Device restart from the Desktop waits for the user's confirmation")
    func deviceRestartAsksFirst() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )
        workspace.start()
        #expect(await eventually { workspace.isReady })

        workspace.requestDeviceRestartConfirmation()
        #expect(workspace.restartDeviceConfirmationRequested)
        #expect(workspace.state != .restarting)
        workspace.cancelDeviceRestartConfirmation()
        #expect(!workspace.restartDeviceConfirmationRequested)
        #expect(await service.restartDeviceCallCount() == 0)

        workspace.requestDeviceRestartConfirmation()
        workspace.restartDevice()
        #expect(!workspace.restartDeviceConfirmationRequested)
        #expect(workspace.state == .restarting)
        #expect(await eventually { workspace.isReady })
        #expect(await service.restartDeviceCallCount() == 1)
        await workspace.stop()
    }

    @MainActor
    @Test("Device restart quiesces local owners, reboots through the daemon, and reopens the device")
    func deviceRestartQuiescesAndReopens() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        #expect(workspace.canRestartDevice)
        await workspace.logs.setTarget(applicationID: "app.fixture")
        #expect(await eventually { await service.logFollowCallCount() == 1 })
        let probesBefore = await service.probeCallCount()

        workspace.restartDevice()

        #expect(workspace.state == .restarting)
        #expect(!workspace.canRestartDevice)
        #expect(!workspace.canStopDevice)
        #expect(!workspace.acceptsInput)
        #expect(await eventually { workspace.isReady })
        #expect(await service.restartDeviceCallCount() == 1)
        #expect(await service.logFollowCloseCountAtRestart() == 1)
        #expect(await service.probeCallCount() > probesBefore)
        #expect(await service.stopDeviceCallCount() == 0)
        #expect(await service.startDeviceCallCount() == 0)
        #expect(workspace.canRestartDevice)
        await workspace.stop()
    }

    @MainActor
    @Test("A failed restart reports it and Retry restarts again")
    func failedRestartRetriesRestart() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        await service.failNextRestart()

        workspace.restartDevice()

        #expect(await eventually {
            if case .failed = workspace.state { return true }
            return false
        })
        #expect(workspace.failedPowerAction == .restart)
        #expect(workspace.presentedError != nil)

        workspace.retry()

        #expect(await eventually { workspace.isReady })
        #expect(await service.restartDeviceCallCount() == 2)
        await workspace.stop()
    }

    @MainActor
    @Test("A stopped device offers no restart")
    func stoppedDeviceCannotRestart() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.state == .stopped })
        #expect(!workspace.canRestartDevice)
        workspace.restartDevice()
        #expect(workspace.state == .stopped)
        #expect(await service.restartDeviceCallCount() == 0)
        await workspace.stop()
    }

    @MainActor
    @Test("Device Hub opens only on request and input keeps working with it open")
    func deviceWindowPresentationKeepsInput() async {
        let service = CoreRuntimeServiceSpy()
        let screenCommands = ScreenCommandSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service,
            screenCommandSender: screenCommands
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        #expect(await service.deviceWindowPresentationCallCount() == 0)
        #expect(workspace.canShowDevice)

        workspace.showDevice()

        #expect(await eventually {
            await service.deviceWindowPresentationCallCount() == 1 && workspace.canShowDevice
        })
        #expect(workspace.acceptsInput)
        workspace.home()
        #expect(await eventually { workspace.acceptsInput && workspace.inputState == .succeeded })
        #expect(screenCommands.commands == [.home])
        #expect(workspace.presentedError == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("A single-panel workspace never offers or reads a pose")
    func singlePanelHasNoPose() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        #expect(!workspace.isFoldable)
        workspace.setPose(.book)
        for _ in 0..<100 { await Task.yield() }
        #expect(workspace.fold == nil)
        #expect(await service.foldReadCount() == 0)
        #expect(await service.requestedPoses().isEmpty)
        await workspace.stop()
    }

    @MainActor
    @Test("A foldable workspace reads its pose and changes it only on request")
    func foldablePose() async {
        let service = CoreRuntimeServiceSpy()
        await service.makeFoldable(pose: .closed)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady && workspace.fold?.pose == .closed })
        #expect(workspace.isFoldable)
        #expect(await service.requestedPoses().isEmpty)

        workspace.setPose(.laptop)
        #expect(!workspace.acceptsInput)
        // The model starts toward the pose on the click, before the daemon answers.
        #expect(workspace.fold?.pose == .laptop)
        #expect(await eventually { workspace.fold?.pose == .laptop && workspace.acceptsInput })
        #expect(await service.requestedPoses() == [.laptop])
        #expect(workspace.presentedError == nil)
        await workspace.stop()
        #expect(workspace.fold == nil)
    }

    @MainActor
    @Test("A pose leaves the orientation to the daemon: kept, or the tent's and laptop's own")
    func pillPoseKeepsOrientation() async {
        let service = CoreRuntimeServiceSpy()
        await service.makeFoldable(pose: .closed, orientation: "landscapeLeft")
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady && workspace.fold?.pose == .closed })
        let held = "landscapeLeft"
        #expect(workspace.fold?.physicalOrientation == held)
        workspace.setPose(.book)
        // The model starts toward the book held as the device is now.
        #expect(workspace.fold?.physicalOrientation == held)
        #expect(await eventually { workspace.acceptsInput && workspace.fold?.physicalOrientation == held })
        workspace.setPose(.open)
        #expect(await eventually { workspace.acceptsInput && workspace.fold?.pose == .open })
        #expect(workspace.fold?.physicalOrientation == held)
        #expect(await service.requestedPoses() == [.book, .open])
        await workspace.stop()
    }

    @MainActor
    @Test("A hinge drag reads the fold back once, after it ends")
    func hingeDragReadsFoldOnce() async {
        let service = CoreRuntimeServiceSpy()
        await service.makeFoldable(pose: .open)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )
        workspace.start()
        #expect(await eventually { workspace.isReady && workspace.fold?.pose == .open })
        let readsBefore = await service.foldReadCount()
        for step in 0 ..< 20 {
            workspace.driveHinge(to: 180 - Double(step))
            for _ in 0 ..< 20 { await Task.yield() }
        }
        #expect(await service.foldReadCount() == readsBefore)
        #expect(workspace.hingeDriveAngle == 161)
        workspace.endHingeDrive()
        // Released, the slider stays where the drag left it, never the pre-drag reading.
        #expect(workspace.hingeDriveAngle == nil)
        #expect(workspace.fold?.hingeAngleDegrees == 161)
        #expect(await eventually { await service.foldReadCount() == readsBefore + 1 })
        await workspace.stop()
    }

    @MainActor
    @Test("A released drag keeps its angle until the reading moves")
    func hingeDragNearPresetKeepsAngle() async {
        let service = CoreRuntimeServiceSpy()
        await service.makeFoldable(pose: .open, hingeReading: 180)
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )
        workspace.start()
        #expect(await eventually { workspace.isReady && workspace.fold?.pose == .open })
        let readsBefore = await service.foldReadCount()
        // The spy still reads open at 180°: within noise of a drag left at 178.5°.
        workspace.driveHinge(to: 178.5)
        workspace.endHingeDrive()
        #expect(await eventually { await service.foldReadCount() > readsBefore })
        for _ in 0 ..< 50 { await Task.yield() }
        #expect(workspace.fold?.hingeAngleDegrees == 178.5)
        #expect(workspace.fold?.pose == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("A pose that fails is presented and leaves the last known pose")
    func failedPoseIsPresented() async {
        let service = CoreRuntimeServiceSpy()
        await service.makeFoldable(pose: .book)
        await service.failNextPose()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady && workspace.fold?.pose == .book })
        workspace.setPose(.tent)
        #expect(workspace.fold?.pose == .tent)
        #expect(await eventually { workspace.presentedError != nil && workspace.acceptsInput })
        #expect(workspace.presentedError?.technicalCode == "timeout")
        // The failed change reads the fold again rather than trusting its own preview.
        #expect(await eventually { workspace.fold?.pose == .book })
        await workspace.stop()
    }

    @MainActor
    @Test("Approved camera cold boot uses common device lifecycle and reconciles the Tool")
    func cameraColdBootReconcilesWorkspace() async {
        let service = CoreRuntimeServiceSpy()
        await service.enableCameraColdBootScenario()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady && !workspace.applications.isBusy })
        await workspace.camera.activate(applicationID: "app.fixture")
        #expect(await eventually { workspace.camera.presentationState == .ready })

        workspace.camera.selectSourceKind(.webcam)
        workspace.camera.selectWebcam(id: "host-camera-42")
        workspace.camera.applySelectedWebcam()
        #expect(await eventually { workspace.camera.needsColdBoot && !workspace.camera.isMutating })
        workspace.camera.requestColdBootConfirmation()
        #expect(workspace.camera.coldBootRequest != nil)

        workspace.confirmCameraColdBoot()

        #expect(await eventually {
            let stopped = await service.stopDeviceCallCount()
            let started = await service.startDeviceCallCount()
            return workspace.isReady
                && workspace.camera.runtime?.state == .active
                && workspace.camera.health?.healthy == true
                && workspace.camera.lastActivationConfirmed == true
                && workspace.stream.state != .closed
                && stopped == 1
                && started == 1
        })
        await workspace.stop()
    }

    @MainActor
    @Test("Device shutdown waits for accepted Application work to finish teardown")
    func deviceShutdownWaitsForApplicationTeardown() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually {
            workspace.isReady && !workspace.applications.isBusy
        })
        await service.blockNextLaunch()
        workspace.applications.launch(relaunch: false)
        #expect(await eventually { await service.launchCallCount() == 1 })

        workspace.requestDeviceStopConfirmation()
        workspace.confirmDeviceStop()

        #expect(await eventually {
            await service.launchCancellationCallCount() == 1
        })
        #expect(workspace.applications.isBusy)
        #expect(await service.stopDeviceCallCount() == 0)

        await service.resumeLaunch()
        #expect(await eventually {
            let stopCount = await service.stopDeviceCallCount()
            return workspace.state == .stopped
                && !workspace.applications.isBusy
                && stopCount == 1
        })
        await workspace.stop()
    }

    @MainActor
    @Test("A failed shutdown rereads devices and accepts an effect that landed")
    func failedDeviceShutdownReconcilesLandedEffect() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextStopAfterLanding()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        let initialCatalogCalls = await service.deviceCatalogCallCount()
        workspace.requestDeviceStopConfirmation()
        workspace.confirmDeviceStop()

        #expect(await eventually { workspace.state == .stopped })
        #expect(workspace.presentedError == nil)
        #expect(await service.deviceCatalogCallCount() > initialCatalogCalls)
        await workspace.stop()
    }

    @MainActor
    @Test("A listing older than the pushed landing never puts a stopped device back to transitioning")
    func staleListingLosesToPushedStop() async {
        let service = CoreRuntimeServiceSpy()
        await service.failNextStopAfterLanding()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()
        #expect(await eventually { workspace.isReady })
        // The listing reads the device still shutting down and answers after the push landed.
        await service.holdNextCatalog(returning: [CoreRuntimeServiceSpy.device(id: "ios:first", state: .transitioning)])
        workspace.requestDeviceStopConfirmation()
        workspace.confirmDeviceStop()
        #expect(await eventually { await service.isHoldingCatalog() })

        workspace.updateDevice(CoreRuntimeServiceSpy.device(id: "ios:first", state: .stopped))
        await service.releaseCatalog()

        // Well inside the 60 s landing deadline: the pushed state stands.
        #expect(await eventually(timeout: .seconds(5)) { workspace.state == .stopped })
        #expect(workspace.device.state == .stopped)
        #expect(workspace.presentedError == nil)
        await workspace.stop()
    }

    @MainActor
    @Test("Application mutations are not cancelled by a concurrent action")
    func serializesApplicationMutations() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })
        await service.blockNextLaunch()

        controller.launch(relaunch: false)
        #expect(await eventually { await service.launchCallCount() == 1 })
        controller.activate()
        await Task.yield()

        #expect(await service.activateCallCount() == 0)
        #expect(controller.isBusy)

        await service.resumeLaunch()
        #expect(await eventually { !controller.isBusy })
        controller.activate()
        #expect(await eventually { await service.activateCallCount() == 1 })
        await controller.stop()
    }

    @MainActor
    @Test("A ready workspace resolves provider artwork without delaying readiness")
    func resolvesDeviceFrame() async {
        let service = CoreRuntimeServiceSpy()
        await service.provideDeviceFrame(CoreRuntimeServiceSpy.deviceFrame())
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        workspace.start()

        #expect(await eventually { workspace.isReady })
        #expect(await eventually { workspace.deviceFrame.frame?.revision == "frame-fixture" })
        #expect(workspace.geometry == workspace.deviceFrame.frame?.screenGeometry)
        await workspace.stop()
    }

    @MainActor
    @Test("Replacing a workspace closes its active log follow")
    func replacingWorkspaceClosesLogFollow() async {
        let service = CoreRuntimeServiceSpy()
        let state = DesktopAppState(service: service)

        state.start()
        #expect(await eventually { state.catalogState == .loaded })
        state.selectDevice("ios:first")
        #expect(await eventually {
            state.workspace?.device.id == "ios:first" && state.workspace?.isReady == true
        })
        guard let firstWorkspace = state.workspace else {
            Issue.record("The first workspace was not created")
            return
        }

        await firstWorkspace.logs.setTarget(applicationID: "app.fixture")
        #expect(await eventually { await service.logFollowCallCount() == 1 })

        state.selectDevice("ios:second")

        #expect(await eventually {
            let closeCount = await service.logFollowCloseCallCount()
            return state.workspace?.device.id == "ios:second"
                && state.workspace?.isReady == true
                && closeCount == 1
        })
        #expect(await service.logFollowCallCount() == 1)
        state.stop()
    }

    @MainActor
    @Test("Stopping a workspace tears down every Tool controller")
    func workspaceStopTearsDownToolControllers() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(
            device: CoreRuntimeServiceSpy.device(id: "ios:first"),
            service: service
        )

        await workspace.location.activate()
        await workspace.network.activate(applicationID: "app.fixture")
        await workspace.camera.activate(applicationID: "app.fixture")
        await workspace.biometrics.setDemand(.promptNotice, active: true)
        await workspace.stop()

        #expect(workspace.location.presentationState == .inactive)
        #expect(workspace.network.presentationState == .idle)
        #expect(workspace.camera.presentationState == .inactive)
        #expect(workspace.biometrics.presentationState == .inactive)
    }
}

@Suite("Application controller")
struct ApplicationControllerTests {
    @MainActor
    @Test("Application presence follows live updates without replacing the selected app")
    func applicationPresenceFollowsLiveUpdates() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually {
            controller.selectedPresence == .foreground && !controller.isBusy
        })
        #expect(await eventually {
            await service.activeApplicationContextFollowCount() == 1
        })

        await service.setApplicationPresence(.background)

        #expect(await eventually {
            controller.selectedPresence == .background
        })
        #expect(controller.selectedApplicationID == "app.fixture")
        controller.start()
        #expect(await service.activeApplicationContextFollowCount() == 1)
        #expect(await service.activeApplicationInventoryFollowCount() == 1)
        #expect(await service.applicationContextFiniteCallCount() == 0)
        await controller.stop()
        // The subscription ends with the consumer; the fixture counts it on termination.
        #expect(await eventually { await service.applicationContextFollowCloseCallCount() == 1 })
        #expect(await service.activeApplicationContextFollowCount() == 0)
    }

    @MainActor
    @Test("An app installed or removed elsewhere shows without any refresh")
    func inventoryChangesArriveOnTheTopic() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory?.applications.map(\.id) == ["app.fixture"] })

        await service.setInstalledApplications(["app.fixture", "app.installed.elsewhere"])

        #expect(await eventually {
            controller.inventory?.applications.map(\.id) == ["app.fixture", "app.installed.elsewhere"]
        })
        #expect(controller.selectedApplicationID == "app.fixture")
        #expect(controller.inventoryError == nil)

        await service.setInstalledApplications(["app.installed.elsewhere"])

        #expect(await eventually { controller.selectedApplicationID == nil })
        #expect(controller.inventory?.applications.map(\.id) == ["app.installed.elsewhere"])
        await controller.stop()
    }

    @MainActor
    @Test("Application icons revalidate by revision and update the selected identity")
    func applicationIconRevalidatesByRevision() async {
        let service = CoreRuntimeServiceSpy()
        await service.provideApplicationIcon(Self.icon(revision: "icon-v1"))
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually {
            controller.selectedApplicationIcon?.revision == "icon-v1"
        })
        #expect(await service.applicationIconRevisionHints() == [nil])

        // An inventory change (an update installed elsewhere) asks again with the known revision.
        await service.setInstalledApplications(["app.fixture", "app.second"])
        #expect(await eventually {
            let hints = await service.applicationIconRevisionHints()
            return hints.count == 2
        })
        #expect(await service.applicationIconRevisionHints() == [nil, "icon-v1"])
        #expect(controller.selectedApplicationIcon?.revision == "icon-v1")

        await service.provideApplicationIcon(Self.icon(revision: "icon-v2"))
        await service.setInstalledApplications(["app.fixture", "app.second", "app.third"])
        #expect(await eventually {
            controller.selectedApplicationIcon?.revision == "icon-v2"
        })
        #expect((await service.applicationIconRevisionHints()).last == "icon-v1")
        await controller.stop()
    }

    private static func icon(revision: String) -> DesktopApplicationIcon {
        DesktopApplicationIcon(
            data: Data([0x89, 0x50, 0x4e, 0x47]),
            mediaType: "image/png",
            revision: revision
        )!
    }

    @MainActor
    @Test("The context action uses presence rather than device platform")
    func contextActionUsesPresence() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        await service.setApplicationPresence(.background)
        controller.start()
        #expect(await eventually {
            controller.selectedPresence == .background && !controller.isBusy
        })
        controller.bringSelectedApplicationForward()
        #expect(await eventually { await service.activateCallCount() == 1 })

        await service.setApplicationPresence(.notRunning)
        #expect(await eventually {
            controller.selectedPresence == .notRunning && !controller.isBusy
        })
        controller.bringSelectedApplicationForward()
        #expect(await eventually { await service.launchCallCount() == 1 })
        await controller.stop()
    }

    @MainActor
    @Test("A failed selection does not publish an optimistic application")
    func failedSelectionPreservesConfirmedApplication() async {
        let service = CoreRuntimeServiceSpy()
        await service.setApplications(
            ["app.fixture", "app.rejected"],
            selectedApplicationID: "app.fixture"
        )
        await service.failSelection("app.rejected")
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })

        controller.select("app.rejected")

        #expect(controller.selectedApplicationID == "app.fixture")
        #expect(await eventually {
            if case .failed = controller.operationState { return !controller.isBusy }
            return false
        })
        #expect(controller.selectedApplicationID == "app.fixture")
        #expect(controller.activeOperation == nil)
        guard case let .failed(_, operation, _) = controller.lifecycleFeedback else {
            Issue.record("The failed selection did not publish lifecycle feedback")
            return
        }
        #expect(operation == .select)
        #expect(controller.presentedError == nil)
        await controller.stop()
    }

    @MainActor
    @Test("A lifecycle success is typed and never triggers a re-read")
    func lifecycleProgressAndSuccessAreTyped() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })
        await service.blockNextLaunch()

        controller.launch(relaunch: false)

        #expect(controller.activeOperation?.operation == .launch)
        guard let generation = controller.activeOperation?.generation else {
            Issue.record("The launch did not expose its operation generation")
            return
        }
        #expect(await eventually { await service.launchCallCount() == 1 })

        await service.resumeLaunch()
        #expect(await eventually { !controller.isBusy })
        #expect(controller.activeOperation == nil)
        #expect(controller.operationState == .succeeded)
        #expect(controller.lifecycleFeedback == .succeeded(
            generation: generation,
            operation: .launch
        ))
        #expect(await service.applicationContextFiniteCallCount() == 0)
        await controller.stop()
    }

    @MainActor
    @Test("Relaunch is distinct from launch before awaiting the provider")
    func relaunchIsTypedBeforeAwait() async {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })
        await service.blockNextLaunch()

        controller.launch(relaunch: true)

        #expect(controller.activeOperation?.operation == .relaunch)
        #expect(await eventually { await service.launchCallCount() == 1 })
        let stop = Task { await controller.stop() }
        await Task.yield()
        #expect(controller.isBusy)
        await service.resumeLaunch()
        await stop.value
        #expect(controller.activeOperation == nil)
        #expect(controller.lifecycleFeedback == nil)
    }

    @MainActor
    @Test("A package event invalidates push eligibility even when the app list looks the same")
    func pushEligibilityFollowsPackageChanges() async {
        let service = CoreRuntimeServiceSpy()
        await service.setApplications(["app.fixture"], selectedApplicationID: "app.fixture")
        let controller = ApplicationController(deviceID: "android:first", service: service)
        controller.start()
        #expect(await eventually { controller.selectedApplication?.id == "app.fixture" })
        let revision = controller.inventoryRevision
        await service.setInstalledApplications(["app.fixture"])
        #expect(await eventually { controller.inventoryRevision > revision })
        #expect(controller.selectedApplication?.id == "app.fixture")
        await controller.stop()
    }

    @MainActor
    @Test("Push sends the editor document only to the app still selected on that device")
    func pushUsesConfirmedSelection() async throws {
        let service = CoreRuntimeServiceSpy()
        await service.setApplications(["app.fixture", "app.other"], selectedApplicationID: "app.fixture")
        let controller = ApplicationController(deviceID: "ios:first", service: service)
        controller.start()
        #expect(await eventually { controller.selectedApplication?.id == "app.fixture" })
        let payload = Data(#"{"aps":{"alert":"Ready"},"order":{"id":42}}"#.utf8)
        let receipt = try await controller.sendPush(payload, to: "app.fixture")
        #expect(receipt.deviceID == "ios:first")
        #expect(receipt.applicationID == "app.fixture")
        #expect(receipt.notificationsAllowed == nil)
        controller.select("app.other")
        #expect(await eventually { controller.selectedApplication?.id == "app.other" })
        await #expect(throws: CancellationError.self) {
            try await controller.sendPush(payload, to: "app.fixture")
        }
        #expect(await service.receivedPushes == [payload])
        await controller.stop()
    }

    @MainActor
    @Test("Uninstalling the selected application clears the confirmed selection")
    func uninstallSelectedApplicationClearsSelection() async throws {
        let service = CoreRuntimeServiceSpy()
        await service.setApplications(["app.fixture"], selectedApplicationID: "app.fixture")
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })

        controller.uninstall()

        #expect(await eventually { controller.operationState == .succeeded && !controller.isBusy })
        #expect(controller.selectedApplicationID == nil)
        #expect(await eventually { controller.inventory?.applications.isEmpty == true })
        #expect(controller.inventory?.selectedApplicationID == nil)
        let receipt = try #require(controller.lastReceipt)
        #expect(receipt.operation == .uninstall)
        #expect(receipt.selectedApplicationID == nil)
        await controller.stop()
    }

    @MainActor
    @Test("A refused destructive effect asks first, and Confirm runs it again confirmed")
    func destructiveEffectAsksBeforeConfirming() async throws {
        let service = CoreRuntimeServiceSpy()
        await service.gateConfirmation(effect: "application.reset")
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })

        controller.reset("app.fixture")

        #expect(await eventually { controller.pendingConfirmation != nil })
        #expect(controller.pendingConfirmation?.effect == .applicationReset)
        #expect(await service.resetCallCount() == 0)

        let pending = try #require(controller.pendingConfirmation)
        pending.retry()
        #expect(await eventually { await service.resetCallCount() == 1 })
        #expect(await eventually { controller.operationState == .succeeded })
        await controller.stop()
    }

    @MainActor
    @Test("A refused reversible effect runs again confirmed, with no request to answer")
    func reversibleEffectConfirmsItself() async {
        let service = CoreRuntimeServiceSpy()
        await service.gateConfirmation(effect: "device.restart")
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })

        controller.terminate("app.fixture")

        #expect(await eventually { await service.terminateCallCount() == 1 })
        #expect(await eventually { controller.operationState == .succeeded })
        #expect(controller.pendingConfirmation == nil)
        await controller.stop()
    }

    @MainActor
    @Test("A late cancelled selection cannot overwrite the next application")
    func lateCancelledSelectionDoesNotCorruptNextSelection() async {
        let service = CoreRuntimeServiceSpy()
        await service.setApplications(
            ["app.fixture", "app.slow", "app.fast"],
            selectedApplicationID: "app.fixture"
        )
        await service.blockSelection("app.slow")
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually { controller.inventory != nil && !controller.isBusy })

        controller.select("app.slow")
        #expect(await eventually { await service.selectionCallCount("app.slow") == 1 })
        #expect(controller.activeOperation?.operation == .select)
        let stop = Task { await controller.stop() }
        await Task.yield()
        #expect(controller.isBusy)
        await service.resumeSelection("app.slow")
        await stop.value
        #expect(controller.activeOperation == nil)
        #expect(controller.lifecycleFeedback == nil)
        #expect(await service.selectionCompletionCount("app.slow") == 1)

        controller.select("app.fast")
        #expect(await eventually {
            controller.selectedApplicationID == "app.fast" && !controller.isBusy
        })
        let feedbackAfterFastSelection = controller.lifecycleFeedback
        guard case .succeeded(_, .select) = feedbackAfterFastSelection else {
            Issue.record("The current selection did not publish success feedback")
            return
        }

        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(controller.selectedApplicationID == "app.fast")
        #expect(controller.operationState == .succeeded)
        #expect(controller.lifecycleFeedback == feedbackAfterFastSelection)
        await controller.stop()
    }

    @MainActor
    @Test("Artifact policy failures do not start installation")
    func rejectedArtifactDoesNotInstall() async throws {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "ios:first", service: service)
        let artifact = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).apk")
        try Data([0x01]).write(to: artifact)
        defer { try? FileManager.default.removeItem(at: artifact) }

        let accepted = controller.install(candidates: [artifact], platform: .iOS)

        #expect(!accepted)
        #expect(await service.installCallCount() == 0)
        guard case let .failed(error) = controller.operationState else {
            Issue.record("The controller did not expose the artifact policy failure")
            return
        }
        #expect(error.kind == .invalidRequest)
        #expect(error.technicalCode == "application_artifact_extension_unsupported")
        #expect(error.localizationKey.key == "application.install.error.unsupported_artifact")
        #expect(controller.activeOperation == nil)
        guard case let .failed(_, operation, lifecycleError) = controller.lifecycleFeedback else {
            Issue.record("The invalid install did not publish lifecycle feedback")
            return
        }
        #expect(operation == .install)
        #expect(lifecycleError == error)
        #expect(controller.presentedError == nil)
    }

    @MainActor
    @Test("A valid platform artifact starts one installation")
    func validArtifactInstallsOnce() async throws {
        let service = CoreRuntimeServiceSpy()
        let controller = ApplicationController(deviceID: "android:first", service: service)
        let artifact = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).apk")
        try Data([0x01]).write(to: artifact)
        defer { try? FileManager.default.removeItem(at: artifact) }

        let accepted = controller.install(candidates: [artifact], platform: .android)

        #expect(accepted)
        #expect(await eventually {
            await service.installCallCount() == 1 && !controller.isBusy
        })
        #expect(await service.lastInstalledArtifactURL() == artifact.standardizedFileURL)
        #expect(controller.activeOperation == nil)
        guard case .succeeded(_, .install) = controller.lifecycleFeedback else {
            Issue.record("The installation did not publish success feedback")
            return
        }
        await controller.stop()
    }

    @MainActor
    @Test("A failed initial applications reading stops loading and recovers on retry")
    func failedInventoryReadingStopsLoadingAndRetries() async {
        let service = CoreRuntimeServiceSpy()
        let timeout = TrailClientError(
            code: .timeout,
            message: "list apps timed out",
            retryable: true
        )
        await service.setInitialApplicationInventoryFailure(timeout)
        await service.setFiniteApplicationsFailures([timeout])
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually {
            controller.inventoryError?.kind == .timeout && !controller.isLoadingInventory
        })
        #expect(controller.inventory == nil)
        #expect(controller.availability == .unknown)

        await service.blockFiniteApplications()
        controller.retryInventory()
        #expect(controller.inventoryError == nil)
        #expect(controller.isLoadingInventory)
        #expect(await eventually { await service.finiteApplicationsCallCount() == 1 })

        await service.resumeFiniteApplications()
        #expect(await eventually {
            controller.inventoryError?.kind == .timeout && !controller.isLoadingInventory
        })

        controller.retryInventory()
        #expect(await eventually {
            controller.inventory?.applications.map(\.id) == ["app.fixture"]
                && controller.inventoryError == nil
                && !controller.isLoadingInventory
        })
        #expect(controller.availability == .available)
        #expect(await service.finiteApplicationsCallCount() == 2)
        await controller.stop()
        #expect(!controller.isLoadingInventory)
        #expect(controller.inventoryError == nil)
        #expect(controller.availability == .unknown)
    }

    @MainActor
    @Test("A topic update arriving during retry cancels the pending retry")
    func topicInventoryUpdateSupersedesPendingRetry() async {
        let service = CoreRuntimeServiceSpy()
        let timeout = TrailClientError(
            code: .timeout,
            message: "list apps timed out",
            retryable: true
        )
        await service.setInitialApplicationInventoryFailure(timeout)
        await service.setFiniteApplicationsFailures([timeout])
        let controller = ApplicationController(deviceID: "ios:first", service: service)

        controller.start()
        #expect(await eventually {
            controller.inventoryError?.kind == .timeout && !controller.isLoadingInventory
        })

        await service.blockFiniteApplications()
        controller.retryInventory()
        #expect(await eventually { await service.finiteApplicationsCallCount() == 1 })
        #expect(controller.isLoadingInventory)

        await service.setInstalledApplications(["app.fixture", "app.second"])
        #expect(await eventually {
            controller.inventory?.applications.map(\.id) == ["app.fixture", "app.second"]
                && !controller.isLoadingInventory
        })

        let returnsBefore = await service.finiteApplicationsReturnCount()
        await service.resumeFiniteApplications()
        // The superseded retry's call has ended: whatever it brings must now have been dropped.
        #expect(await eventually { await service.finiteApplicationsReturnCount() == returnsBefore + 1 })
        for _ in 0..<10 {
            await Task.yield()
        }

        #expect(controller.inventoryError == nil)
        #expect(controller.availability == .available)
        await controller.stop()
    }
}

@MainActor
/// Polls on a wall-clock deadline. @MainActor tests interleave at every await, so a count of
/// `Task.yield()` turns measures how many other tests ran, not time, and the count ran out
/// whenever the whole suite shared the main actor.
private func eventually(
    timeout: Duration = .seconds(10),
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(1))
    }
    return await predicate()
}

private enum CoreRuntimeTestError: Error {
    case unavailable
}

@MainActor
private final class ScreenCommandSpy: ScreenCommandSending {
    private(set) var commands: [ScreenStreamCommand] = []

    func sendCommand(_ command: ScreenStreamCommand) async throws {
        commands.append(command)
    }
}

private actor CoreRuntimeServiceSpy: DesktopServicing {
    private(set) var receivedPushes: [Data] = []

    func sendPush(deviceID: String, applicationID: String, payload: Data) async throws -> SimulatedPushReceipt {
        receivedPushes.append(payload)
        return SimulatedPushReceipt(deviceID: deviceID, applicationID: applicationID, notificationsAllowed: nil)
    }

    private(set) var forgottenDeviceIDs: [String] = []
    private(set) var deletedDeviceIDs: [String] = []
    private(set) var usedDeviceIDs: [String] = []
    private(set) var releasedDeviceIDs: [String] = []
    private(set) var watchStreamOpens: [String] = []
    private var watchStarted: AsyncStream<Void>.Continuation?
    private var watchHold: CheckedContinuation<Void, Never>?
    private(set) var takeOverCalls = 0
    private var daemonBootID = "desktop-tests"
    private var ensureDaemonCalls = 0
    private var shutdownDaemonRequests: [Bool] = []
    private(set) var retirementBootIDs: [String] = []
    private(set) var observationsClosed = false
    private(set) var observationsClosedAtRetirement = false
    private(set) var logCloseCountAtRetirement: Int?
    private var shutdownProgress: [String] = []
    private var shutdownFailure: (any Error)?

    func failShutdown(with error: any Error, afterReporting names: [String] = []) {
        shutdownFailure = error
        shutdownProgress = names
    }
    private var ensureFailures: [TrailClientError] = []
    private var screenshotCalls = 0
    private var screenInfoCalls = 0
    /// The geometry the fake `screenGeometry` topic publishes; nil is the default portrait phone.
    private var publishedGeometry: MirrorScreenGeometry?
    private var geometryObservations: [
        UUID: AsyncThrowingStream<
            DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>,
            any Error
        >.Continuation
    ] = [:]
    private var installCalls = 0
    private var installedArtifactURLs: [URL] = []
    private var launchCalls = 0
    /// The wire effect the daemon refuses with `confirmation_required` until the call carries the yes.
    private var gatedEffect: String?
    private var terminateCalls = 0
    private var resetCalls = 0
    private var launchCancellations = 0
    private var activateCalls = 0
    private var logFollowCalls = 0
    private var logFollowCloseCalls = 0
    private var startDeviceCalls = 0
    private var stopDeviceCalls = 0
    private var restartDeviceCalls = 0
    private var logFollowCloseCountWhenDeviceRestarted: Int?
    private var shouldFailRestart = false
    private var logFollowCloseCountWhenDeviceStopped: Int?
    private var shouldFailStopAfterLanding = false
    private var shouldBlockScreenshot = false
    private var shouldFailScreenshot = false
    private var shouldBlockLaunch = false
    private var installedApplicationIDs = ["app.fixture"]
    private var selectedApplicationID: String? = "app.fixture"
    private var applicationPresence: DesktopApplicationPresence = .foreground
    private var applicationContextSequence: UInt64 = 1
    private var applicationContextFollowContinuations: [
        UUID: AsyncThrowingStream<DesktopObserved<DesktopApplicationContext>, any Error>.Continuation
    ] = [:]
    private var applicationContextFollowCloseCalls = 0
    private var applicationContextFiniteCalls = 0
    private var applicationInventoryContinuations: [
        UUID: AsyncThrowingStream<
            DesktopObserved<Result<DesktopApplicationInventory, any Error>>,
            any Error
        >.Continuation
    ] = [:]
    private var initialApplicationInventoryFailure: TrailClientError?
    private var finiteApplicationsFailures: [TrailClientError] = []
    private var finiteApplicationsCalls = 0
    private var finiteApplicationsReturns = 0
    private var blockNextFiniteApplications = false
    private var finiteApplicationsContinuation: CheckedContinuation<Void, Never>?
    private var providedApplicationIcon: DesktopApplicationIcon?
    private var iconRevisionHints: [String?] = []
    private var failedSelectionIDs: Set<String> = []
    private var blockedSelectionIDs: Set<String> = []
    private var selectionContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var selectionCalls: [String: Int] = [:]
    private var selectionCompletions: [String: Int] = [:]
    private var screenshotContinuation: CheckedContinuation<Void, Never>?
    private var launchContinuation: CheckedContinuation<Void, Never>?
    private var sequence: UInt64 = 0
    private var inputCalls: [String] = []
    private var deviceCatalogCalls = 0
    private var catalogObservation:
        AsyncThrowingStream<DesktopObserved<DesktopDeviceCatalog>, any Error>.Continuation?
    private var catalogObservationOpens = 0
    private var catalogFailures: [TrailClientError] = []
    private var probeCalls = 0
    private var screenStreamOpens = 0
    private let firstScreenStream = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var probeFailuresRemaining = 0
    private var lockedProbesRemaining = 0
    private var reportsLock = false
    private var lockObservation: AsyncThrowingStream<DesktopObserved<DesktopDeviceProbeReading>, any Error>.Continuation?
    private var deviceWindowPresentationCalls = 0
    private var hingeReading: Double?
    private var foldable = false
    private var currentPose: FoldPoseName?
    private var currentOrientation: String?
    private var poseRequests: [FoldPoseName] = []
    private var foldReads = 0
    private var shouldFailPose = false
    private var providedDeviceFrame: MirrorDeviceFrame?
    private var cameraColdBootScenarioEnabled = false
    private var pendingCameraSource: DesktopCameraSource?
    private var cameraActivationConfirmed = false
    private var catalogDevices = CoreRuntimeServiceSpy.defaultDevices

    nonisolated static let defaultDevices = [
        device(id: "ios:first"),
        device(id: "ios:second"),
    ]

    /// The default catalog with every device off: nothing opens a workspace on its own.
    nonisolated static let stoppedDevices = defaultDevices.map { device(id: $0.id, state: .stopped) }

    nonisolated static func device(
        id: String,
        state: DesktopDeviceState = .started
    ) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: id,
            platform: .iOS,
            name: id,
            runtime: "iOS Test",
            state: state,
            readiness: .notProbed,
            diagnosticCode: nil
        )
    }

    nonisolated static func deviceFrame() -> MirrorDeviceFrame {
        let frameRect = CGRect(x: 0, y: 0, width: 424, height: 878)
        return MirrorDeviceFrame(
            revision: "frame-fixture",
            screenGeometry: MirrorScreenGeometry(
                viewportX: 0,
                viewportY: 0,
                viewportWidth: 390,
                viewportHeight: 844,
                pixelWidth: 1_170,
                pixelHeight: 2_532,
                scale: 3,
                orientation: "portrait",
                physicalOrientation: nil
            ),
            frameSize: frameRect.size,
            displayRect: CGRect(x: 17, y: 17, width: 390, height: 844),
            cornerRadii: MirrorDeviceFrameCornerRadii(
                topLeft: 44,
                topRight: 44,
                bottomRight: 44,
                bottomLeft: 44
            ),
            layers: [MirrorDeviceFrameLayer(
                role: .shellOverlay,
                maskPolarity: nil,
                pixelSize: frameRect.size,
                sourceRect: frameRect,
                destinationRect: frameRect,
                contentType: "image/png",
                data: Data([1]),
                sha256: "frame-layer-fixture"
            )]
        )
    }

    func blockNextScreenshot() {
        shouldBlockScreenshot = true
    }

    func failNextScreenshot() {
        shouldFailScreenshot = true
    }

    func provideDeviceFrame(_ frame: MirrorDeviceFrame) {
        providedDeviceFrame = frame
    }

    func setDevices(_ devices: [DesktopDevice]) {
        catalogDevices = devices
    }

    /// The daemon pushing the catalog after something outside the Desktop changed a device.
    func pushDevices(_ devices: [DesktopDevice]) {
        catalogDevices = devices
        catalogObservation?.yield(.value(DesktopDeviceCatalog(devices: devices, diagnostics: [])))
    }

    func deviceCatalogObservationCount() -> Int {
        catalogObservationOpens
    }

    /// The daemon ending the catalog subscription for good.
    func endCatalogObservation() {
        catalogObservation?.finish()
        catalogObservation = nil
    }

    func observeDeviceCatalog() async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceCatalog>, any Error> {
        catalogObservationOpens += 1
        let (updates, continuation) = AsyncThrowingStream.makeStream(
            of: DesktopObserved<DesktopDeviceCatalog>.self,
            throwing: (any Error).self
        )
        catalogObservation = continuation
        return updates
    }

    func failNextStopAfterLanding() {
        shouldFailStopAfterLanding = true
    }

    func failNextProbes(_ count: Int) {
        probeFailuresRemaining = count
    }

    /// The next probes find the device locked (the last of them unlocking); then unlocked.
    func reportLockedProbes(_ count: Int) {
        lockedProbesRemaining = count
        reportsLock = true
    }

    func enableCameraColdBootScenario() {
        cameraColdBootScenarioEnabled = true
        pendingCameraSource = nil
        cameraActivationConfirmed = false
    }

    func setApplications(_ applicationIDs: [String], selectedApplicationID: String?) {
        installedApplicationIDs = applicationIDs
        self.selectedApplicationID = selectedApplicationID
        publishApplicationInventory()
        publishApplicationContext()
    }

    /// An install or removal by anyone else (the CLI, the MCP): the daemon pushes the new list.
    func setInstalledApplications(_ applicationIDs: [String]) {
        installedApplicationIDs = applicationIDs
        publishApplicationInventory()
    }

    func setApplicationPresence(_ presence: DesktopApplicationPresence) {
        applicationPresence = presence
        publishApplicationContext()
    }

    private func publishApplicationContext() {
        applicationContextSequence &+= 1
        let context = makeApplicationContext(deviceID: "ios:first")
        for continuation in applicationContextFollowContinuations.values {
            continuation.yield(.value(context))
        }
    }

    private func publishApplicationInventory() {
        let inventory = makeApplicationInventory()
        for continuation in applicationInventoryContinuations.values {
            continuation.yield(.value(.success(inventory)))
        }
    }

    func setInitialApplicationInventoryFailure(_ error: TrailClientError?) {
        initialApplicationInventoryFailure = error
    }

    func setFiniteApplicationsFailures(_ errors: [TrailClientError]) {
        finiteApplicationsFailures = errors
    }

    func blockFiniteApplications() {
        blockNextFiniteApplications = true
    }

    func resumeFiniteApplications() {
        blockNextFiniteApplications = false
        finiteApplicationsContinuation?.resume()
        finiteApplicationsContinuation = nil
    }

    func finiteApplicationsCallCount() -> Int { finiteApplicationsCalls }
    /// How many finite `applications` calls have ended (returned or thrown).
    func finiteApplicationsReturnCount() -> Int { finiteApplicationsReturns }

    func activeApplicationInventoryFollowCount() -> Int { applicationInventoryContinuations.count }

    func provideApplicationIcon(_ icon: DesktopApplicationIcon) {
        providedApplicationIcon = icon
    }

    func failSelection(_ applicationID: String) {
        failedSelectionIDs.insert(applicationID)
    }

    func blockSelection(_ applicationID: String) {
        blockedSelectionIDs.insert(applicationID)
    }

    func resumeSelection(_ applicationID: String) {
        selectionContinuations.removeValue(forKey: applicationID)?.resume()
    }

    func resumeScreenshot() {
        screenshotContinuation?.resume()
        screenshotContinuation = nil
    }

    func blockNextLaunch() {
        shouldBlockLaunch = true
    }

    func resumeLaunch() {
        launchContinuation?.resume()
        launchContinuation = nil
    }

    func screenshotCallCount() -> Int { screenshotCalls }
    func screenInfoCallCount() -> Int { screenInfoCalls }

    /// A turn made outside the Desktop: the daemon's `screenGeometry` topic pushes it.
    func publishGeometry(_ geometry: MirrorScreenGeometry) {
        publishedGeometry = geometry
        for observation in geometryObservations.values { observation.yield(.value(.success(geometry))) }
    }
    func installCallCount() -> Int { installCalls }
    func lastInstalledArtifactURL() -> URL? { installedArtifactURLs.last }
    func launchCallCount() -> Int { launchCalls }
    func terminateCallCount() -> Int { terminateCalls }
    func resetCallCount() -> Int { resetCalls }
    func gateConfirmation(effect: String) { gatedEffect = effect }

    private func requireConfirmation() throws {
        guard let gatedEffect, !TrailCallConfirmation.isConfirmed else { return }
        throw TrailClientError(
            code: .confirmationRequired,
            message: "Needs the person's yes.",
            details: [.init(key: "effect", value: gatedEffect)]
        )
    }
    func launchCancellationCallCount() -> Int { launchCancellations }
    func activateCallCount() -> Int { activateCalls }
    func selectionCallCount(_ applicationID: String) -> Int { selectionCalls[applicationID, default: 0] }
    func selectionCompletionCount(_ applicationID: String) -> Int {
        selectionCompletions[applicationID, default: 0]
    }
    func logFollowCallCount() -> Int { logFollowCalls }
    func logFollowCloseCallCount() -> Int { logFollowCloseCalls }
    func stopDeviceCallCount() -> Int { stopDeviceCalls }
    func startDeviceCallCount() -> Int { startDeviceCalls }
    func restartDeviceCallCount() -> Int { restartDeviceCalls }
    func logFollowCloseCountAtRestart() -> Int? { logFollowCloseCountWhenDeviceRestarted }
    func failNextRestart() { shouldFailRestart = true }
    func logFollowCloseCountAtStop() -> Int? { logFollowCloseCountWhenDeviceStopped }
    func deviceCatalogCallCount() -> Int { deviceCatalogCalls }
    func ensureDaemonCallCount() -> Int { ensureDaemonCalls }
    func shutdownDaemonCalls() -> [Bool] { shutdownDaemonRequests }
    func probeCallCount() -> Int { probeCalls }
    func screenStreamOpenCount() -> Int { screenStreamOpens }
    func deviceWindowPresentationCallCount() -> Int { deviceWindowPresentationCalls }
    func foldReadCount() -> Int { foldReads }
    func requestedPoses() -> [FoldPoseName] { poseRequests }

    func makeFoldable(
        pose: FoldPoseName?,
        hingeReading: Double? = nil,
        orientation: String? = nil
    ) {
        foldable = true
        currentPose = pose
        self.hingeReading = hingeReading
        currentOrientation = orientation
    }

    func failNextPose() {
        shouldFailPose = true
    }
    func inputCallKinds() -> [String] { inputCalls }
    func applicationContextFollowCloseCallCount() -> Int { applicationContextFollowCloseCalls }
    func applicationContextFiniteCallCount() -> Int { applicationContextFiniteCalls }
    func applicationIconRevisionHints() -> [String?] { iconRevisionHints }
    func activeApplicationContextFollowCount() -> Int {
        applicationContextFollowContinuations.count
    }

    func setDaemonBootID(_ bootID: String) {
        daemonBootID = bootID
    }

    func daemonStatus() async -> DaemonPresentationState {
        .running(DesktopDaemonIdentity(
            bootID: daemonBootID,
            processID: 42,
            baseURL: URL(string: "http://127.0.0.1:42700")!,
            protocolVersion: "0.1"
        ))
    }

    func daemonHealth() async throws -> DesktopDaemonHealth? {
        DesktopDaemonHealth(
            bootID: daemonBootID,
            adapters: [DesktopDaemonAdapterHealth(
                adapterID: "ios-simulator",
                status: .ready,
                diagnosticCode: nil
            )]
        )
    }

    func observeHostReadiness() async -> AsyncThrowingStream<DesktopObserved<DesktopHostReadiness>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(try await service.hostReadiness()))
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }

    func hostReadiness() async throws -> DesktopHostReadiness {
        DesktopHostReadiness(
            canUseTrail: true,
            probes: [DesktopHostReadinessProbe(
                adapterID: "ios-simulator",
                platform: .iOS,
                status: .ready,
                availableDeviceCount: catalogDevices.count,
                diagnosticCode: nil
            )]
        )
    }

    func failNextCatalogs(count: Int, with error: TrailClientError) {
        catalogFailures = Array(repeating: error, count: count)
    }

    func deviceCatalog() async throws -> DesktopDeviceCatalog {
        deviceCatalogCalls += 1
        if !catalogFailures.isEmpty {
            throw catalogFailures.removeFirst()
        }
        if let held = heldCatalogDevices {
            // Read now, answered late: what the listing returns is older than any push meanwhile.
            heldCatalogDevices = nil
            await withCheckedContinuation { catalogHold = $0 }
            return DesktopDeviceCatalog(devices: held, diagnostics: [])
        }
        return DesktopDeviceCatalog(devices: catalogDevices, diagnostics: [])
    }

    private var heldCatalogDevices: [DesktopDevice]?
    private var catalogHold: CheckedContinuation<Void, Never>?

    /// The next listing answers `devices`, and only once `releaseCatalog()` is called.
    func holdNextCatalog(returning devices: [DesktopDevice]) {
        heldCatalogDevices = devices
    }

    func isHoldingCatalog() -> Bool { catalogHold != nil }

    func releaseCatalog() {
        catalogHold?.resume()
        catalogHold = nil
    }

    func runtimeActivities() async throws -> [DesktopRuntimeActivity] { [] }

    func runtimeToolCapabilities(
        deviceID: String
    ) async throws -> [DesktopRuntimeToolCapability] { [] }

    func failNextEnsures(count: Int, with error: TrailClientError) {
        ensureFailures = Array(repeating: error, count: count)
    }

    func finishObservationsForExit() async {
        observationsClosed = true
    }

    func retireDaemonIfIdle(bootID: String) async throws -> Bool {
        retirementBootIDs.append(bootID)
        observationsClosedAtRetirement = observationsClosed
        logCloseCountAtRetirement = logFollowCloseCalls
        if let shutdownFailure { throw shutdownFailure }
        return true
    }

    func shutdownDaemon(
        shuttingDownDevices: Bool,
        onProgress: @escaping @Sendable ([String]) -> Void
    ) async throws {
        shutdownDaemonRequests.append(shuttingDownDevices)
        if shuttingDownDevices { onProgress(shutdownProgress) }
        if let shutdownFailure { throw shutdownFailure }
    }

    func ensureDaemon() async throws -> DesktopDaemonIdentity {
        ensureDaemonCalls += 1
        if !ensureFailures.isEmpty {
            throw ensureFailures.removeFirst()
        }
        return DesktopDaemonIdentity(
            bootID: daemonBootID,
            processID: 42,
            baseURL: URL(string: "http://127.0.0.1:42700")!,
            protocolVersion: "0.1"
        )
    }

    func devices() async throws -> [DesktopDevice] {
        catalogDevices
    }

    func startDevice(deviceID: String) async throws -> DesktopDevice {
        startDeviceCalls += 1
        let started = Self.device(id: deviceID)
        if let index = catalogDevices.firstIndex(where: { $0.id == deviceID }) {
            catalogDevices[index] = started
        }
        return started
    }

    func takeOverDevice(deviceID _: String) async throws {
        takeOverCalls += 1
    }

    func forgetDevice(deviceID: String) async throws {
        forgottenDeviceIDs.append(deviceID)
    }

    func deleteDevice(deviceID: String) async throws {
        deletedDeviceIDs.append(deviceID)
    }

    func useDevice(deviceID: String) async throws {
        usedDeviceIDs.append(deviceID)
    }

    func releaseDevice(deviceID: String) async throws {
        releasedDeviceIDs.append(deviceID)
    }

    func restartDevice(deviceID: String) async throws -> DesktopDevice {
        restartDeviceCalls += 1
        logFollowCloseCountWhenDeviceRestarted = logFollowCloseCalls
        if shouldFailRestart {
            shouldFailRestart = false
            throw CoreRuntimeTestError.unavailable
        }
        let restarted = Self.device(id: deviceID)
        if let index = catalogDevices.firstIndex(where: { $0.id == deviceID }) {
            catalogDevices[index] = restarted
        }
        return restarted
    }

    func stopDevice(deviceID: String) async throws -> DesktopDevice {
        stopDeviceCalls += 1
        logFollowCloseCountWhenDeviceStopped = logFollowCloseCalls
        let stopped = Self.device(id: deviceID, state: .stopped)
        if let index = catalogDevices.firstIndex(where: { $0.id == deviceID }) {
            catalogDevices[index] = stopped
        }
        if shouldFailStopAfterLanding {
            shouldFailStopAfterLanding = false
            throw CoreRuntimeTestError.unavailable
        }
        return stopped
    }

    func probe(deviceID: String) async throws -> DesktopDeviceProbe {
        probeCalls += 1
        if probeFailuresRemaining > 0 {
            probeFailuresRemaining -= 1
            throw TrailClientError(
                code: .timeout,
                message: "The fixture session probe timed out.",
                retryable: true
            )
        }
        var lock: DesktopDeviceLock?
        if reportsLock {
            lock = switch lockedProbesRemaining {
            case 0: .unlocked
            case 1: .unlocking
            default: .locked
            }
            lockedProbesRemaining = max(0, lockedProbesRemaining - 1)
        }
        return DesktopDeviceProbe(
            sessionID: "session-\(deviceID)",
            generation: 1,
            readiness: .ready,
            released: true,
            roundTripMilliseconds: 1,
            deviceLock: lock
        )
    }

    /// The daemon's `deviceLock` topic: probes once per read while subscribed, and stops reading
    /// once the lock no longer holds the Session back (nothing changes after that in this fake).
    func observeDeviceLock(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopDeviceProbeReading>, any Error> {
        let (updates, continuation) = AsyncThrowingStream.makeStream(
            of: DesktopObserved<DesktopDeviceProbeReading>.self,
            throwing: (any Error).self
        )
        lockObservation = continuation
        let poll = Task {
            while !Task.isCancelled {
                let reading: DesktopDeviceProbeReading
                do {
                    reading = .success(try await self.probe(deviceID: deviceID))
                } catch {
                    reading = .failure(error)
                }
                continuation.yield(.value(reading))
                if case let .success(probe) = reading, probe.deviceLock?.holdsSessionBack != true { return }
                do {
                    try await Task.sleep(for: .milliseconds(10))
                } catch {
                    // The subscription ended between reads.
                    return
                }
            }
        }
        continuation.onTermination = { _ in poll.cancel() }
        return updates
    }

    func showDevice(deviceID _: String) async throws {
        deviceWindowPresentationCalls += 1
    }

    func applications(deviceID: String) async throws -> DesktopApplicationInventory {
        finiteApplicationsCalls += 1
        defer { finiteApplicationsReturns += 1 }
        if blockNextFiniteApplications {
            await withCheckedContinuation { continuation in
                finiteApplicationsContinuation = continuation
            }
        }
        if !finiteApplicationsFailures.isEmpty {
            throw finiteApplicationsFailures.removeFirst()
        }
        return makeApplicationInventory()
    }

    func observeApplications(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopApplicationInventory, any Error>>, any Error> {
        let id = UUID()
        let pair = AsyncThrowingStream<
            DesktopObserved<Result<DesktopApplicationInventory, any Error>>,
            any Error
        >.makeStream()
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.closeApplicationInventoryFollow(id: id) }
        }
        applicationInventoryContinuations[id] = pair.continuation
        if let initialApplicationInventoryFailure {
            pair.continuation.yield(.value(.failure(initialApplicationInventoryFailure)))
        } else {
            pair.continuation.yield(.value(.success(makeApplicationInventory())))
        }
        return pair.stream
    }

    private func closeApplicationInventoryFollow(id: UUID) {
        applicationInventoryContinuations.removeValue(forKey: id)?.finish()
    }

    private func makeApplicationInventory() -> DesktopApplicationInventory {
        DesktopApplicationInventory(
            applications: installedApplicationIDs.map { applicationID in
                DesktopApplication(
                    id: applicationID,
                    name: applicationID,
                    isSystem: false,
                    bundlePath: nil
                )
            },
            selectedApplicationID: selectedApplicationID
        )
    }

    func applicationContext(deviceID: String) async throws -> DesktopApplicationContext {
        applicationContextFiniteCalls += 1
        return makeApplicationContext(deviceID: deviceID)
    }

    func observeApplicationContext(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopApplicationContext>, any Error> {
        let id = UUID()
        let pair = AsyncThrowingStream<DesktopObserved<DesktopApplicationContext>, any Error>.makeStream()
        pair.continuation.onTermination = { [weak self] _ in
            Task { await self?.closeApplicationContextFollow(id: id) }
        }
        applicationContextFollowContinuations[id] = pair.continuation
        pair.continuation.yield(.value(makeApplicationContext(deviceID: deviceID)))
        return pair.stream
    }

    private func makeApplicationContext(deviceID: String) -> DesktopApplicationContext {
        DesktopApplicationContext(
            deviceID: deviceID,
            sessionID: "session-\(deviceID)",
            sessionGeneration: 1,
            selectedApplicationID: selectedApplicationID,
            presence: selectedApplicationID == nil ? .unknown : applicationPresence,
            observedApplicationID: applicationPresence == .foreground
                ? selectedApplicationID
                : nil,
            hint: nil,
            revision: DesktopApplicationContextRevision(
                generation: 1,
                sequence: applicationContextSequence
            ),
            health: .healthy,
            lastFailureCode: nil
        )
    }

    private func closeApplicationContextFollow(id: UUID) {
        guard let continuation = applicationContextFollowContinuations.removeValue(forKey: id)
        else {
            return
        }
        applicationContextFollowCloseCalls += 1
        continuation.finish()
    }

    func applicationIcon(
        deviceID: String,
        applicationID: String,
        revisionHint: String?
    ) async throws -> DesktopApplicationIconLoadResult {
        _ = deviceID
        _ = applicationID
        iconRevisionHints.append(revisionHint)
        guard let providedApplicationIcon else {
            return .unavailable(.providerUnavailable)
        }
        if revisionHint == providedApplicationIcon.revision {
            return .unchanged(revision: providedApplicationIcon.revision)
        }
        return .available(providedApplicationIcon)
    }

    func selectApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopApplicationReceipt {
        selectionCalls[applicationID, default: 0] += 1
        if blockedSelectionIDs.remove(applicationID) != nil {
            await withCheckedContinuation { continuation in
                selectionContinuations[applicationID] = continuation
            }
        }
        selectionCompletions[applicationID, default: 0] += 1
        if failedSelectionIDs.remove(applicationID) != nil {
            throw CoreRuntimeTestError.unavailable
        }
        selectedApplicationID = applicationID
        publishApplicationContext()
        return receipt(
            .select,
            applicationID: applicationID,
            selectedApplicationID: selectedApplicationID
        )
    }

    func installApplication(
        deviceID: String,
        artifactURL: URL
    ) async throws -> DesktopApplicationReceipt {
        installCalls += 1
        installedArtifactURLs.append(artifactURL)
        return receipt(.install, applicationID: "app.fixture")
    }

    func uninstallApplication(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopApplicationReceipt {
        installedApplicationIDs.removeAll { $0 == applicationID }
        if selectedApplicationID == applicationID {
            selectedApplicationID = nil
        }
        publishApplicationInventory()
        publishApplicationContext()
        return receipt(
            .uninstall,
            applicationID: applicationID,
            selectedApplicationID: selectedApplicationID
        )
    }

    func launchApplication(
        deviceID: String,
        applicationID: String?,
        relaunch: Bool,
        arguments: [String]
    ) async throws -> DesktopApplicationReceipt {
        launchCalls += 1
        if shouldBlockLaunch {
            shouldBlockLaunch = false
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    launchContinuation = continuation
                }
            } onCancel: {
                Task { await self.recordLaunchCancellation() }
            }
        }
        return receipt(.launch, applicationID: applicationID)
    }

    func activateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> DesktopApplicationReceipt {
        activateCalls += 1
        return receipt(.activate, applicationID: applicationID)
    }

    func terminateApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> DesktopApplicationReceipt {
        try requireConfirmation()
        terminateCalls += 1
        return receipt(.terminate, applicationID: applicationID)
    }

    func resetApplication(
        deviceID: String,
        applicationID: String?
    ) async throws -> DesktopApplicationReceipt {
        try requireConfirmation()
        resetCalls += 1
        return receipt(.reset, applicationID: applicationID)
    }

    func openURL(deviceID: String, url: URL) async throws -> DesktopApplicationReceipt {
        receipt(.openURL, applicationID: nil)
    }

    func screenInfo(deviceID: String) async throws -> MirrorScreenGeometry {
        screenInfoCalls += 1
        return currentGeometry()
    }

    /// The daemon's `screenGeometry` topic: the current geometry on subscribe, then each one
    /// `publishGeometry` pushes. No read of `screenInfo`.
    func observeScreenGeometry(
        deviceID _: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>, any Error> {
        let (updates, continuation) = AsyncThrowingStream.makeStream(
            of: DesktopObserved<Result<MirrorScreenGeometry, PresentationError>>.self,
            throwing: (any Error).self
        )
        let id = UUID()
        geometryObservations[id] = continuation
        continuation.yield(.value(.success(currentGeometry())))
        continuation.onTermination = { _ in
            Task { await self.removeGeometryObservation(id) }
        }
        return updates
    }

    private func removeGeometryObservation(_ id: UUID) {
        geometryObservations.removeValue(forKey: id)
    }

    private func currentGeometry() -> MirrorScreenGeometry {
        publishedGeometry ?? MirrorScreenGeometry(
            viewportX: 0,
            viewportY: 0,
            viewportWidth: 390,
            viewportHeight: 844,
            pixelWidth: 1_170,
            pixelHeight: 2_532,
            scale: 3,
            orientation: "portrait",
            physicalOrientation: nil,
            isFoldable: foldable
        )
    }

    func deviceModel(deviceID _: String) async throws -> URL? {
        nil
    }

    /// The device's fold as the daemon's `fold` topic pushes it: the reading now, then each
    /// change. Stands in for the daemon's own source, so it counts as no read of the client's.
    nonisolated func observeDeviceFold(deviceID _: String) -> AsyncThrowingStream<MirrorFoldObservation, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var last: MirrorDeviceFold??
                while !Task.isCancelled {
                    let reading = await self.observedFold()
                    if last == nil || last! != reading {
                        last = reading
                        continuation.yield(reading.map { .available($0) } ?? .unavailable(
                            TrailClientError(code: .capabilityUnavailable, message: "The device has no fold.")
                        ))
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(20))
                    } catch {
                        break
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func observedFold() -> MirrorDeviceFold? {
        guard foldable else { return nil }
        return MirrorDeviceFold(
            pose: currentPose,
            hingeAngleDegrees: hingeReading,
            physicalOrientation: currentOrientation
        )
    }

    func deviceFold(deviceID _: String) async throws -> MirrorDeviceFold {
        foldReads += 1
        guard foldable else { throw CoreRuntimeTestError.unavailable }
        return MirrorDeviceFold(
            pose: currentPose,
            hingeAngleDegrees: hingeReading,
            physicalOrientation: currentOrientation
        )
    }

    func changeDevicePose(deviceID _: String, pose: FoldPoseName) async throws -> MirrorDeviceFold {
        poseRequests.append(pose)
        if shouldFailPose {
            shouldFailPose = false
            throw TrailClientError(
                code: .timeout,
                message: "The foldable did not light the expected panel in time.",
                retryable: true
            )
        }
        currentPose = pose
        // As the daemon: the tent and the laptop turn to their own orientation, others keep it.
        if let own = pose.ownOrientation { currentOrientation = own }
        return MirrorDeviceFold(pose: pose, physicalOrientation: currentOrientation)
    }

    func resolveDeviceFrame(deviceID: String) async throws -> MirrorDeviceFrame {
        guard let providedDeviceFrame else { throw CoreRuntimeTestError.unavailable }
        return providedDeviceFrame
    }

    func captureImage(deviceID: String, applicationID: String?, fullPage: Bool) async throws -> DesktopScreenshot {
        var screenshot = try await screenshot(deviceID: deviceID)
        let geometry = ScreenGeometry(
            viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 2000),
            pixelSize: .init(width: 1170, height: 6000), scale: 3, orientation: .portrait
        )
        if fullPage {
            screenshot = DesktopScreenshot(png: Data(), geometry: MirrorScreenGeometry(geometry), sha256: "fixture")
        }
        screenshot.capture = Capture(
            captureID: "01JBX3K9Q8M2T7V5C4N6R1H0\(deviceID.count % 10)Z",
            kind: .image,
            name: "Capture",
            deviceID: deviceID,
            applicationID: nil,
            phase: .ready,
            createdAt: Date(),
            path: NSTemporaryDirectory(),
            foldable: false,
            preview: nil,
            image: fullPage ? CaptureImage(
                file: "screen.png", width: 1170, height: 6000, geometry: geometry,
                hingeAngleDegrees: nil, view: nil, pageStop: "end", pageCount: 3
            ) : nil,
            video: nil
        )
        return screenshot
    }

    func screenshot(deviceID: String) async throws -> DesktopScreenshot {
        screenshotCalls += 1
        if shouldFailScreenshot {
            shouldFailScreenshot = false
            throw CoreRuntimeTestError.unavailable
        }
        if shouldBlockScreenshot {
            shouldBlockScreenshot = false
            await withCheckedContinuation { continuation in
                screenshotContinuation = continuation
            }
        }
        return DesktopScreenshot(
            png: Data(),
            geometry: try await screenInfo(deviceID: deviceID),
            sha256: "fixture"
        )
    }

    func observePerception(
        deviceID: String,
        applicationID: String,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopPerceptionReading>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func tap(deviceID: String, point: CGPoint) async throws -> DesktopInputReceipt {
        input("tap")
    }

    func swipe(
        deviceID: String,
        from: CGPoint,
        to: CGPoint
    ) async throws -> DesktopInputReceipt {
        input("swipe")
    }

    func type(deviceID: String, text: String) async throws -> DesktopInputReceipt {
        input("type")
    }

    func pressKey(deviceID: String, key: InputKey) async throws -> DesktopInputReceipt {
        input("key:\(key.rawValue)")
    }

    func home(deviceID: String) async throws -> DesktopInputReceipt {
        input("home")
    }

    func back(deviceID: String) async throws -> DesktopInputReceipt {
        input("back")
    }

    func appSwitcher(deviceID: String) async throws -> DesktopInputReceipt {
        input("appSwitcher")
    }

    func shake(deviceID: String) async throws -> DesktopInputReceipt {
        input("shake")
    }

    func openScreenStream(deviceID: String) async throws -> ScreenStream {
        screenStreamOpens += 1
        if screenStreamOpens == 1 {
            firstScreenStream.continuation.yield(deviceID)
            firstScreenStream.continuation.finish()
        }
        throw CoreRuntimeTestError.unavailable
    }

    func firstScreenStreamDeviceID() async -> String? {
        var iterator = firstScreenStream.stream.makeAsyncIterator()
        return await iterator.next()
    }

    func holdNextWatch() -> AsyncStream<Void> {
        let (started, signal) = AsyncStream<Void>.makeStream()
        watchStarted = signal
        return started
    }

    func releaseWatch() {
        watchHold?.resume()
        watchHold = nil
    }

    func watchScreenStream(deviceID: String) async throws -> ScreenStream {
        watchStreamOpens.append(deviceID)
        if let signal = watchStarted {
            watchStarted = nil
            await withCheckedContinuation {
                watchHold = $0
                signal.yield()
                signal.finish()
            }
        }
        throw CoreRuntimeTestError.unavailable
    }

    func logsCapability(deviceID: String) async throws -> DesktopLogsCapability {
        let ready = DesktopToolOperationAvailability(
            status: .ready,
            diagnostic: nil
        )
        return DesktopLogsCapability(backfill: ready, follow: ready)
    }

    func logBackfill(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopLogBackfill {
        DesktopLogBackfill(
            entries: [],
            truncated: false,
            droppedLineCount: 0,
            diagnosticCodes: []
        )
    }

    func followLogs(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopLogFollowSubscription {
        logFollowCalls += 1
        let (events, continuation) = AsyncThrowingStream<DesktopLogFollowEvent, any Error>.makeStream()
        return DesktopLogFollowSubscription(
            sessionID: "logs-session-\(deviceID)",
            generation: UInt64(logFollowCalls),
            events: events,
            close: { [self] in
                continuation.finish()
                await recordLogFollowClose()
            }
        )
    }

    func accessibilityCapability(deviceID: String) async throws -> DesktopAccessibilityCapability {
        let unavailable = DesktopToolOperationAvailability(status: .unavailable, diagnostic: nil)
        return DesktopAccessibilityCapability(
            tree: unavailable,
            hitTest: unavailable,
            settingsRead: unavailable,
            settingsSet: unavailable,
            settingsRestore: unavailable
        )
    }

    func captureAccessibilityObservation(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> DesktopAccessibilityObservation {
        throw CoreRuntimeTestError.unavailable
    }

    func observeAccessibilityTree(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func accessibilitySettings(deviceID: String) async throws -> DesktopAccessibilitySettings {
        throw CoreRuntimeTestError.unavailable
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: DesktopAccessibilitySettingKey,
        value: String
    ) async throws -> DesktopAccessibilitySettingMutation {
        throw CoreRuntimeTestError.unavailable
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: DesktopAccessibilitySettings
    ) async throws -> DesktopAccessibilitySettings {
        throw CoreRuntimeTestError.unavailable
    }

    func restartAccessibilityService(deviceID: String) async throws -> Bool {
        throw CoreRuntimeTestError.unavailable
    }

    func permissionsCapability(deviceID: String) async throws -> DesktopPermissionsCapability {
        let unavailable = DesktopPermissionsOperationAvailability(status: .unavailable, diagnostic: nil)
        return DesktopPermissionsCapability(list: unavailable, set: unavailable, reset: unavailable)
    }

    func appPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        throw CoreRuntimeTestError.unavailable
    }

    func setAppPermission(
        deviceID: String,
        applicationID: String,
        kind: DesktopPermissionKind,
        status: DesktopPermissionStatus
    ) async throws -> DesktopPermissionsCatalog {
        throw CoreRuntimeTestError.unavailable
    }

    func resetAppPermissions(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPermissionsCatalog {
        throw CoreRuntimeTestError.unavailable
    }

    func biometricsCapability(deviceID: String) async throws -> DesktopBiometricsCapability {
        let unavailable = DesktopBiometricsOperationAvailability(
            status: .unavailable,
            diagnostic: DesktopBiometricsDiagnostic(code: "biometrics_unavailable")
        )
        return DesktopBiometricsCapability(
            detectPrompt: unavailable,
            getEnrollment: unavailable,
            setEnrollment: unavailable,
            match: unavailable,
            nonMatch: unavailable
        )
    }

    func detectBiometricPrompt(
        deviceID: String
    ) async throws -> DesktopBiometricPromptSnapshot {
        throw CoreRuntimeTestError.unavailable
    }

    func biometricEnrollment(
        deviceID: String
    ) async throws -> DesktopBiometricEnrollmentSnapshot {
        throw CoreRuntimeTestError.unavailable
    }

    func setBiometricEnrollment(
        deviceID: String,
        enrolled: Bool
    ) async throws -> DesktopBiometricEnrollmentSnapshot {
        throw CoreRuntimeTestError.unavailable
    }

    func respondToBiometricPrompt(
        deviceID: String,
        outcome: DesktopBiometricMatchOutcome
    ) async throws -> DesktopBiometricMatchReceipt {
        throw CoreRuntimeTestError.unavailable
    }

    func appDataCapability(deviceID: String) async throws -> DesktopAppDataCapability {
        let unavailable = DesktopToolOperationAvailability(status: .unavailable, diagnostic: nil)
        return DesktopAppDataCapability(
            listSources: unavailable,
            readContent: unavailable,
            readTable: unavailable
        )
    }

    func appDataSources(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopAppDataSourceCatalog {
        throw CoreRuntimeTestError.unavailable
    }

    func appDataContent(
        deviceID: String,
        applicationID: String,
        sourceID: String
    ) async throws -> DesktopAppDataContent {
        throw CoreRuntimeTestError.unavailable
    }

    func appDataTable(
        deviceID: String,
        applicationID: String,
        sourceID: String,
        tableID: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) async throws -> DesktopAppDataTablePage {
        throw CoreRuntimeTestError.unavailable
    }

    func deepLinksCapability(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinksCapability {
        throw CoreRuntimeTestError.unavailable
    }

    func listDeepLinks(
        target: DesktopDeepLinksTarget
    ) async throws -> DesktopDeepLinkCollection {
        throw CoreRuntimeTestError.unavailable
    }

    func saveDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL,
        name: String
    ) async throws -> DesktopSavedDeepLink {
        throw CoreRuntimeTestError.unavailable
    }

    func deleteDeepLink(
        target: DesktopDeepLinksTarget,
        id: String
    ) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func openDeepLink(
        target: DesktopDeepLinksTarget,
        url: URL
    ) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func performanceCapability(deviceID: String) async throws -> DesktopPerformanceCapability {
        DesktopPerformanceCapability(
            sample: DesktopToolOperationAvailability(status: .unavailable, diagnostic: nil)
        )
    }

    func samplePerformance(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopPerformanceSample {
        throw CoreRuntimeTestError.unavailable
    }

    func observeLocation(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopLocationReading>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func observeLocationTrip(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripStatus>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func observeLocationTripPath(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<LocationTripPath>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func observeLocationPlaces() async -> AsyncThrowingStream<DesktopObserved<LocationPlacesSnapshot>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: CoreRuntimeTestError.unavailable) }
    }

    func searchLocationPlaces(query: String, deviceID: String, limit: Int?) async throws -> [LocationPlace] {
        throw CoreRuntimeTestError.unavailable
    }

    func teleport(deviceID: String, coordinates: LocationCoordinates, place: LocationPlace?) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func clearLocation(deviceID: String) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func startLocationTrip(
        deviceID: String,
        destination: LocationTripDestination,
        mode: LocationTravelMode
    ) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func controlLocationTrip(
        deviceID: String,
        action: LocationTripControlAction,
        mode: LocationTravelMode?
    ) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func savePlace(_ place: LocationPlace, id: UUID?, pinned: Bool?) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func setPlacePinned(id: UUID, pinned: Bool) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func deletePlace(id: UUID) async throws {
        throw CoreRuntimeTestError.unavailable
    }

    func networkCapability(deviceID: String) async throws -> DesktopNetworkCapability {
        throw CoreRuntimeTestError.unavailable
    }

    func listHostCameras(deviceID: String) async throws -> DesktopHostCameraCatalog {
        throw CoreRuntimeTestError.unavailable
    }

    func protectedScreen(deviceID: String) async throws -> DesktopProtectedScreen? {
        throw CoreRuntimeTestError.unavailable
    }

    func networkTrafficState(deviceID: String) async throws -> DesktopNetworkTrafficState {
        throw CoreRuntimeTestError.unavailable
    }

    func startNetworkTraffic(
        deviceID: String,
        applicationID: String,
        trafficID: String?,
        javascriptOnly: Bool
    ) async throws -> DesktopNetworkTrafficState {
        throw CoreRuntimeTestError.unavailable
    }

    func stopNetworkTraffic(deviceID: String) async throws -> DesktopNetworkTrafficState {
        throw CoreRuntimeTestError.unavailable
    }

    func relaunchAndAttachNetwork(
        deviceID: String,
        applicationID: String
    ) async throws -> DesktopNetworkTrafficState {
        throw CoreRuntimeTestError.unavailable
    }

    func openNetworkEvents(
        deviceID: String,
        trafficID: String
    ) async throws -> DesktopNetworkEventSubscription {
        throw CoreRuntimeTestError.unavailable
    }

    func describeCamera(deviceID: String) async throws -> DesktopCameraDescription {
        guard cameraColdBootScenarioEnabled else { throw CoreRuntimeTestError.unavailable }
        return cameraDescription(deviceID: deviceID)
    }

    func setCameraSource(
        deviceID: String,
        applicationID: String,
        source: DesktopCameraSource
    ) async throws -> DesktopCameraMutation {
        guard cameraColdBootScenarioEnabled else { throw CoreRuntimeTestError.unavailable }
        pendingCameraSource = source
        cameraActivationConfirmed = false
        return cameraMutation(
            deviceID: deviceID,
            operation: .setSource,
            runtime: cameraRuntime(
                state: .pending,
                source: source,
                applicationID: applicationID
            )
        )
    }

    func clearCamera(deviceID: String) async throws -> DesktopCameraMutation {
        throw CoreRuntimeTestError.unavailable
    }

    func cameraHealth(deviceID: String) async throws -> DesktopCameraHealth {
        guard cameraColdBootScenarioEnabled else { throw CoreRuntimeTestError.unavailable }
        return DesktopCameraHealth(
            healthy: cameraActivationConfirmed,
            runtime: currentCameraRuntime()
        )
    }

    func restartCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation {
        throw CoreRuntimeTestError.unavailable
    }

    func releaseCameraRuntime(deviceID: String) async throws -> DesktopCameraMutation {
        throw CoreRuntimeTestError.unavailable
    }

    func confirmCameraActive(
        deviceID: String
    ) async throws -> (confirmed: Bool, runtime: DesktopCameraRuntime) {
        guard cameraColdBootScenarioEnabled else { throw CoreRuntimeTestError.unavailable }
        cameraActivationConfirmed = stopDeviceCalls > 0 && startDeviceCalls > 0
        return (cameraActivationConfirmed, currentCameraRuntime())
    }

    func captureCameraPreview(
        deviceID: String,
        maxWidth: Int?
    ) async throws -> DesktopCameraPreview? {
        throw CoreRuntimeTestError.unavailable
    }

    func readCameraCodes(deviceID: String) async throws -> DesktopCameraCodesState {
        throw CoreRuntimeTestError.unavailable
    }

    private func cameraDescription(deviceID: String) -> DesktopCameraDescription {
        DesktopCameraDescription(
            deviceID: deviceID,
            sessionID: "camera-session-\(startDeviceCalls)",
            generation: UInt64(startDeviceCalls + 1),
            supportedSources: [.webcam],
            requiresColdBoot: [.webcam],
            coldBootPolicy: .userApprovalRequired,
            coldBootHint: nil,
            appliesOn: .nextCameraOpen,
            surfaces: [],
            previewOrigin: nil,
            frame: nil,
            runtime: currentCameraRuntime(),
            warnings: [],
            correlationID: "camera-correlation"
        )
    }

    private func currentCameraRuntime() -> DesktopCameraRuntime {
        guard let source = pendingCameraSource else {
            return cameraRuntime(state: .off, source: nil, applicationID: nil)
        }
        return cameraRuntime(
            state: cameraActivationConfirmed ? .active : .pending,
            source: source,
            applicationID: "app.fixture"
        )
    }

    private func cameraRuntime(
        state: DesktopCameraRuntimeState,
        source: DesktopCameraSource?,
        applicationID: String?
    ) -> DesktopCameraRuntime {
        DesktopCameraRuntime(
            state: state,
            activeSource: state == .active ? source : nil,
            pendingSource: state == .pending ? source : nil,
            applicationID: applicationID,
            processID: state == .active ? 42 : nil,
            diagnostic: nil
        )
    }

    private func cameraMutation(
        deviceID: String,
        operation: DesktopCameraMutationOperation,
        runtime: DesktopCameraRuntime
    ) -> DesktopCameraMutation {
        DesktopCameraMutation(
            deviceID: deviceID,
            sessionID: "camera-session-\(startDeviceCalls)",
            generation: UInt64(startDeviceCalls + 1),
            operation: operation,
            disposition: .committed,
            runtime: runtime,
            failure: nil,
            rollbackFailure: nil,
            correlationID: "camera-correlation"
        )
    }

    private func recordLogFollowClose() {
        logFollowCloseCalls += 1
    }

    private func recordLaunchCancellation() {
        launchCancellations += 1
    }

    private func receipt(
        _ operation: DesktopApplicationOperation,
        applicationID: String?
    ) -> DesktopApplicationReceipt {
        receipt(
            operation,
            applicationID: applicationID,
            selectedApplicationID: applicationID
        )
    }

    private func receipt(
        _ operation: DesktopApplicationOperation,
        applicationID: String?,
        selectedApplicationID: String?
    ) -> DesktopApplicationReceipt {
        sequence &+= 1
        return DesktopApplicationReceipt(
            operation: operation,
            applicationID: applicationID,
            selectedApplicationID: selectedApplicationID,
            sequence: sequence
        )
    }

    private func input(_ kind: String) -> DesktopInputReceipt {
        inputCalls.append(kind)
        sequence &+= 1
        return DesktopInputReceipt(
            actionID: "action-\(sequence)",
            kind: kind,
            sequence: sequence
        )
    }
}

extension CoreRuntimeServiceSpy {
    func simulatorServicesCatalog() async throws -> TrailSimulatorProfileCatalog {
        throw TrailClientError(code: .capabilityUnavailable, message: "Not part of these tests.")
    }

    func simulatorServices(deviceID _: String, applicationID _: String?) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .capabilityUnavailable, message: "Not part of these tests.")
    }

    func changeSimulatorServices(
        _: TrailSimulatorProfileChange,
        deviceID _: String
    ) async throws -> TrailSimulatorProfile {
        throw TrailClientError(code: .capabilityUnavailable, message: "Not part of these tests.")
    }
}

// MARK: Physical device use on demand (device states E4)

extension CoreRuntimeControllerTests {
    private static func physical(
        _ id: String = "ios-device:phone",
        platform: DesktopDevicePlatform = .iOS,
        usage: DesktopDeviceUsage? = nil,
        presence: DesktopDevicePresence = .connected
    ) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: id,
            platform: platform,
            name: platform == .iOS ? "iPhone" : "Android",
            runtime: platform == .iOS ? "iOS Test" : "Android Test",
            state: presence == .connected ? .started : .unavailable,
            readiness: .notProbed,
            diagnosticCode: nil,
            isPhysical: true,
            transports: [.usb],
            activeTransport: .usb,
            presence: presence,
            usage: usage
        )
    }

    private static func usage(_ state: DesktopDeviceUsageState) -> DesktopDeviceUsage {
        DesktopDeviceUsage(state: state, requested: state != .free, activeOperations: 0)
    }

    @MainActor
    @Test("A connected physical device opens nothing until it is in use")
    func physicalNotInUseOpensNothing() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: Self.physical(), service: service)

        workspace.start()
        await Task.yield()

        #expect(workspace.state == .notInUse)
        #expect(await service.probeCallCount() == 0)
        #expect(!workspace.showsLiveScreen)
        await workspace.stop()
    }

    @MainActor
    @Test("A physical device opens when it becomes in use and closes everything when it leaves")
    func physicalOpensInUseAndClosesOnLeaving() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: Self.physical(), service: service)
        workspace.start()
        #expect(workspace.state == .notInUse)

        workspace.updateDevice(Self.physical(usage: Self.usage(.opening)))
        #expect(workspace.state == .notInUse)
        #expect(await service.probeCallCount() == 0)

        workspace.updateDevice(Self.physical(usage: Self.usage(.inUse)))
        #expect(await eventually { workspace.isReady })
        #expect(await service.probeCallCount() >= 1)

        // The route dropped: Trail brings it back, the workspace closes meanwhile.
        workspace.updateDevice(Self.physical(usage: Self.usage(.reconnecting), presence: .disconnected))
        #expect(workspace.state == .notInUse)
        #expect(!workspace.isReady)

        workspace.updateDevice(Self.physical())
        #expect(workspace.state == .notInUse)
        await workspace.stop()
    }

    @MainActor
    @Test("Use and Stop Using go through the daemon, one at a time")
    func useAndStopUsingCallTheService() async {
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: Self.physical(), service: service)
        workspace.start()

        workspace.useDevice()
        #expect(workspace.isRequestingUse)
        #expect(await eventually { await service.usedDeviceIDs == ["ios-device:phone"] })

        workspace.updateDevice(Self.physical(usage: Self.usage(.inUse)))
        workspace.stopUsing()
        #expect(await eventually { await service.releasedDeviceIDs == ["ios-device:phone"] })
        await workspace.stop()
    }

    @MainActor
    @Test("A device held by another Trail opens a watch stream, switches on holder change, and closes on Take Over or release")
    func heldByOtherTrailWatchesAndCloses() async {
        let holderA = TrailDeviceHolder(
            processID: 101,
            dataHome: "/Users/dev/trail-a",
            executable: "/Users/dev/worktrees/lane-a/.build/debug/traild",
            buildIdentity: "dev-a",
            sinceMilliseconds: 1_000
        )
        let holderB = TrailDeviceHolder(
            processID: 202,
            dataHome: "/Users/dev/trail-b",
            executable: "/Users/dev/worktrees/lane-b/.build/debug/traild",
            buildIdentity: "dev-b",
            sinceMilliseconds: 2_000
        )
        var heldA = Self.physical()
        heldA.holder = holderA
        heldA.reportedDisplayState = .inUseByOtherTrail

        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: heldA, service: service)
        workspace.start()

        #expect(workspace.state == .notInUse)
        #expect(workspace.watchStream != nil)
        #expect(workspace.showsLiveScreen)
        #expect(workspace.canvasStream === workspace.watchStream)
        #expect(!workspace.acceptsInput)
        #expect(!workspace.acceptsApplicationActions)
        #expect(await eventually { await service.watchStreamOpens == [heldA.id] })
        #expect(await service.probeCallCount() == 0)

        // Another Trail takes over: the watch stream reopens against the new holder.
        var heldB = Self.physical()
        heldB.holder = holderB
        heldB.reportedDisplayState = .inUseByOtherTrail
        workspace.updateDevice(heldB)
        #expect(await eventually { await service.watchStreamOpens == [heldA.id, heldB.id] })

        // Take Over closes the watch stream before asking the daemon to take over.
        workspace.takeOverDevice()
        #expect(workspace.watchStream == nil)
        #expect(await eventually { await service.takeOverCalls == 1 && !workspace.isTakingOver })

        // Releasing the holder keeps watchStream closed.
        workspace.updateDevice(Self.physical())
        #expect(workspace.watchStream == nil)
        #expect(!workspace.showsLiveScreen)
        await workspace.stop()
    }

    @MainActor
    @Test("A ready simulator taken over by another Trail switches to watch-only and reopens when released")
    func readySimulatorTakenOverWatchesAndReopens() async {
        let holder = TrailDeviceHolder(
            processID: 303,
            dataHome: "/Users/dev/trail-other",
            executable: "/Users/dev/worktrees/other/.build/debug/traild",
            buildIdentity: "dev-other",
            sinceMilliseconds: 3_000
        )
        let started = DesktopDevice(
            id: "ios-simulator:sim-watch",
            reference: "sim-watch",
            platform: .iOS,
            name: "iPhone Watch",
            runtime: "iOS 27",
            state: .started,
            readiness: .notProbed,
            diagnosticCode: nil
        )
        let service = CoreRuntimeServiceSpy()
        let workspace = DeviceWorkspaceController(device: started, service: service)
        workspace.start()
        #expect(await eventually { workspace.isReady })

        // Another Trail takes over while the workspace is ready: it drops readiness and watches.
        var taken = started
        taken.holder = holder
        taken.reportedDisplayState = .inUseByOtherTrail
        workspace.updateDevice(taken)

        #expect(workspace.watchStream != nil)
        #expect(!workspace.isReady)
        #expect(!workspace.acceptsInput)
        #expect(!workspace.acceptsApplicationActions)
        #expect(await eventually { await service.watchStreamOpens == [started.id] })

        // The other Trail releases it: watch closes and normal readiness resumes.
        workspace.updateDevice(started)
        #expect(workspace.watchStream == nil)
        #expect(await eventually { workspace.isReady })
        await workspace.stop()
    }
}

@Suite("App instance updates alongside the device catalog")
@MainActor
struct DesktopAppInstanceFeedTests {
    private actor Feed: DesktopAppInstanceServicing {
        let target = AppInstance(
            deviceID: "android-instance:0123456789abcdef0123456789abcdef",
            applicationID: "com.example.app", platform: .android, engine: "apksim",
            version: "1", state: .ready, operations: ["snapshot", "tap", "take_screenshot", "start_video", "stop_video"]
        )
        private var pending: [(URL, CheckedContinuation<AppInstance, Never>)] = []
        private var published: [AppInstance] = []
        var opening: [URL] { pending.map { $0.0 } }
        private(set) var confirmed: [String] = []
        private(set) var observing = false
        private let updates = AsyncThrowingStream.makeStream(
            of: DesktopObserved<[AppInstance]>.self, throwing: (any Error).self
        )

        func observeAppInstances() async -> AsyncThrowingStream<DesktopObserved<[AppInstance]>, any Error> {
            observing = true
            updates.continuation.yield(.value([]))
            return updates.stream
        }

        private(set) var launchPorts: [UInt16?] = []
        private(set) var launchSounds: [Bool?] = []
        private(set) var metroRequests: [Bool] = []
        private(set) var foldableRequests: [Bool] = []
        private(set) var offlineRequests: [Bool?] = []

        func openAppInstance(build: URL, loopbackPort: UInt16?, deviceSound: Bool?, metro: Bool, foldable: Bool, offline: Bool?) async throws -> AppInstance {
            launchPorts.append(loopbackPort)
            launchSounds.append(deviceSound)
            metroRequests.append(metro)
            foldableRequests.append(foldable)
            offlineRequests.append(offline)
            if build.lastPathComponent == "Invalid.apk" {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "Invalid Android build.",
                    details: [.init(key: "reason", value: "invalid_android_build")]
                )
            }
            return await withCheckedContinuation { pending.append((build, $0)) }
        }

        func publish(_ entries: [AppInstance]? = nil) {
            published = entries ?? [target]
            updates.continuation.yield(.value(published))
        }

        func respond(_ entry: AppInstance? = nil, at index: Int = 0) {
            pending.remove(at: index).1.resume(returning: entry ?? target)
        }

        func discardAppInstance(deviceID: String) async throws {
            guard TrailCallConfirmation.isConfirmed else { throw CoreRuntimeTestError.unavailable }
            confirmed.append(deviceID)
            publish(published.filter { $0.id != deviceID })
        }
    }

    @Test("A drop selects the instance regardless of which reply arrives first", arguments: [true, false])
    func openAndDiscard(pushFirst: Bool) async throws {
        let service = CoreRuntimeServiceSpy()
        let feed = Feed()
        let id = feed.target.deviceID
        let state = DesktopAppState(service: service, instanceService: feed)
        await service.setDevices([])
        state.start()
        defer { state.stop() }
        try #require(await eventually { await feed.observing })
        try #require(await eventually { await service.deviceCatalogObservationCount() == 1 })
        let build = URL(fileURLWithPath: "/tmp/Example.apk")
        #expect(!state.openAppBuild([]))
        #expect(!state.openAppBuild([build.deletingPathExtension().appendingPathExtension("zip")]))
        try #require(state.openAppBuild([build]))
        try #require(await eventually { await feed.opening == [build] })
        #expect(state.openingAppBuilds.map(\.file) == [build])
        let card = try #require(state.instanceBoard.cards.first)
        #expect(state.destination == .instances)
        #expect(card.isOpening)
        #expect(!state.instanceBoard.acceptsInput(on: card))
        if pushFirst {
            await feed.publish()
            try #require(await eventually { state.devices.map(\.id) == [id] })
            #expect(state.selectedDeviceID == nil)
            await feed.respond()
        } else {
            await feed.respond()
            try #require(await eventually { state.preferredDeviceID == id })
            #expect(state.devices.isEmpty)
            await feed.publish()
        }
        try #require(await eventually { state.workspace?.device.id == id })
        let workspace = try #require(state.workspace)
        #expect(state.instanceBoard.cards.count == 1)
        #expect(state.instanceBoard.single === card)
        #expect(state.catalogDevices.isEmpty)
        #expect(state.inspectorWorkspace === workspace)
        #expect(state.showInstance(id) === workspace)
        #expect(workspace.controls.systemButtons.isEmpty)
        #expect(!workspace.controls.canRotate)
        #expect(workspace.device.supportsVideoCapture)
        #expect(workspace.device.supportsScreenshot)
        #expect(state.openingAppBuilds.isEmpty)
        try #require(state.openAppBuild([URL(fileURLWithPath: "/tmp/Invalid.apk")]))
        try #require(await eventually { state.instanceOpenError != nil })
        #expect(state.instanceOpenError?.localizationKey.key == "error.instance_build_android")
        #expect(state.openingAppBuilds.isEmpty)
        #expect(state.selectedDeviceID == id)
        #expect(await feed.confirmed.isEmpty)
        state.instanceOpenError = nil
        await service.pushDevices([CoreRuntimeServiceSpy.device(id: "ios:first", state: .started)])
        try #require(await eventually { state.devices.map(\.id) == ["ios:first", id] })
        #expect(state.selectedDeviceID == id)

        state.requestDeleteDevice(id)
        let request = try #require(state.deleteRequest)
        #expect(request.isInstance)
        #expect(await feed.confirmed.isEmpty)
        state.confirmDeleteDevice(request)
        try #require(await eventually { state.devices.map(\.id) == ["ios:first"] })
        #expect(state.preferredDeviceID == nil)
        #expect(state.selectedDeviceID == nil)
        #expect(await feed.confirmed == [id])
        #expect(await service.deletedDeviceIDs.isEmpty)
        await service.pushDevices([CoreRuntimeServiceSpy.device(id: "ios:second", state: .started)])
        try #require(await eventually { state.devices.map(\.id) == ["ios:second"] })
        #expect(state.selectedDeviceID == nil)
        #expect(state.workspace == nil)
        state.selectDevice("ios:second")
        #expect(state.selectedDeviceID == "ios:second")
    }

    @Test("Cancelling an opening waits for its receipt and never discards an identical sibling", arguments: [true, false])
    func cancelOpening(pushFirst: Bool) async throws {
        let feed = Feed()
        let state = DesktopAppState(service: CoreRuntimeServiceSpy(), instanceService: feed)
        state.startObservingAppInstances()
        defer { state.stop() }
        try #require(await eventually { state.catalogState == .loaded })
        let first = feed.target
        let second = AppInstance(
            deviceID: "android-instance:" + String(repeating: "b", count: 32),
            applicationID: first.applicationID, platform: first.platform, engine: first.engine,
            version: first.version, state: .ready, operations: first.operations
        )
        let apk = URL(fileURLWithPath: "/tmp/Example.apk")
        try #require(state.openAppBuild([apk]))
        try #require(await eventually { await feed.opening.count == 1 })
        let pending = try #require(state.instanceBoard.cards.first)
        await feed.publish(pushFirst ? [second, first] : [second])
        try #require(await eventually { state.devices.contains { $0.id == second.id } })
        state.cancelOpening(pending)
        state.cancelOpening(pending)
        #expect(pending.cancelling)
        #expect(await feed.confirmed.isEmpty)
        await feed.respond(first)
        try #require(await eventually { state.openingAppBuilds.isEmpty && state.instanceBoard.cards.count == 1 })
        #expect(await feed.confirmed == [first.id])
        #expect(state.instanceBoard.cards.first?.deviceID == second.id)
        #expect(state.selectedDeviceID == nil)
        #expect(state.inspectorWorkspace == nil)
    }

    @Test("Duplicate builds can open together and a slower response cannot take the selection")
    func concurrentDrops() async throws {
        let service = CoreRuntimeServiceSpy()
        let feed = Feed()
        let first = feed.target
        let second = AppInstance(
            deviceID: "android-instance:" + String(repeating: "b", count: 32),
            applicationID: first.applicationID, platform: first.platform, engine: first.engine,
            version: first.version, state: .ready, operations: first.operations
        )
        let third = AppInstance(
            deviceID: "ios-instance:" + String(repeating: "c", count: 32),
            applicationID: first.applicationID, platform: .ios, engine: "appsim",
            version: first.version, state: .ready, operations: first.operations
        )
        let state = DesktopAppState(service: service, instanceService: feed)
        state.startObservingAppInstances()
        defer { state.stop() }
        try #require(await eventually { state.catalogState == .loaded })
        let apk = URL(fileURLWithPath: "/tmp/Example.apk")
        let ios = URL(fileURLWithPath: "/tmp/Example.app")
        #expect(!state.openAppBuild([apk], loopbackPort: 0))
        #expect(!state.openAppBuild([ios], metro: true))
        #expect(!state.openAppBuild([ios, apk], foldable: true))
        #expect(!state.openAppBuild([ios, apk], loopbackPort: 4001, metro: true))
        try #require(state.openAppBuild([apk, apk], loopbackPort: 4001, deviceSound: true, foldable: true, offline: true))
        try #require(await eventually { await feed.opening.count == 2 })
        try #require(state.openAppBuild([ios], loopbackPort: 4002, metro: true))
        try #require(await eventually { await feed.opening.count == 3 })
        #expect(state.openingAppBuilds.map(\.file) == [apk, apk, ios])
        #expect(await feed.launchPorts == [4001, 4001, 4002])
        #expect(await feed.metroRequests == [false, false, true])
        #expect(await feed.foldableRequests == [true, true, false])
        #expect(await feed.offlineRequests == [true, true, nil])
        #expect(await feed.launchSounds == [true, true, nil])
        await feed.publish([third])
        await feed.respond(third, at: 2)
        try #require(await eventually { state.selectedDeviceID == third.id })
        await feed.respond(second, at: 1)
        await feed.respond(first)
        await feed.publish([first, second, third])
        try #require(await eventually { state.openingAppBuilds.isEmpty && state.devices.count == 3 })
        #expect(state.devices[0].runtimeDisplayName != state.devices[1].runtimeDisplayName)
        #expect(state.instanceOpenError == nil)
        #expect(state.selectedDeviceID == third.id)
        #expect(state.instanceBoard.cards.count == 3)
        #expect(state.catalogDevices.isEmpty)
        let selected = try #require(state.instanceBoard.single)
        let firstCard = try #require(state.instanceBoard.card(deviceID: first.id))
        state.selectInstance(firstCard, flags: .command)
        #expect(state.inspectorWorkspace == nil)
        #expect(!state.instanceBoard.acceptsInput(on: selected))
        state.selectDestination(.gallery)
        state.openDeviceLink(try DesktopDeviceLink(deviceID: first.id).url)
        #expect(state.destination == .instances)
        #expect(state.instanceBoard.single === firstCard)
        state.requestDeleteDevice(second.id)
        state.confirmDeleteDevice(try #require(state.deleteRequest))
        try #require(await eventually { state.devices.map(\.id) == [first.id, third.id] })
        #expect(state.selectedDeviceID == first.id)
        #expect(await feed.confirmed == [second.id])
        #expect(await service.deletedDeviceIDs.isEmpty)
    }
}
