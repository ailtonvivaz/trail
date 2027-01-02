import CoreVideo
import Foundation
import Testing
import TrailAppUI
import TrailClient
import TrailMirror
@testable import TrailDesktop

@Suite("App instances in the Desktop")
@MainActor
struct DesktopAppInstanceTests {
    @Test("The buttons, hinge and relaunch confirmation follow one live copy")
    func buttonsAndFold() throws {
        let board = InstanceBoard()
        let android = AppInstance(
            deviceID: "android-instance:" + String(repeating: "b", count: 32),
            applicationID: "com.example.app", platform: .android, engine: "apksim", version: "1",
            state: .ready,
            operations: [
                "press_button.volumeDown", "press_button.cameraControl", "press_button.volumeUp",
                "get_fold", "set_fold", "launch_app.relaunch"
            ]
        )
        let ordinary = app("a", .android)
        let ios = app("c", .ios)
        board.reconcile([android, ordinary, ios])
        let fold = try #require(board.card(deviceID: android.id))
        #expect(fold.usesFoldable)
        #expect(DesktopDevice.temporary(android).instanceButtons == [.volumeUp, .volumeDown, .cameraControl])
        #expect(DesktopDevice.temporary(ordinary).instanceButtons.isEmpty)
        #expect(DesktopDevice.temporary(ios).instanceButtons.isEmpty)
        #expect(board.card(deviceID: ordinary.id)?.usesFoldable == false)
        board.pendingRelaunch = android.id
        board.reconcile([ordinary, android])
        #expect(board.pendingRelaunch == android.id)
        board.reconcile([ordinary])
        #expect(board.pendingRelaunch == nil)
    }

    @Test("Only the card in use shows every picture and a card out of view shows none")
    func videoDemand() throws {
        let board = InstanceBoard()
        board.reconcile([app("a", .ios), app("b", .android)])
        let first = try #require(board.cards.first)
        let second = try #require(board.cards.last)
        #expect(board.cards.map(board.maximumFramesPerSecond) == [1, 1])

        board.select(first)
        #expect(board.cards.map(board.maximumFramesPerSecond) == [nil, 1])
        board.select(second, toggling: true)
        #expect(board.cards.map(board.maximumFramesPerSecond) == [1, 1])

        #expect(board.hiddenReason(inView: true) == nil)
        #expect(board.hiddenReason(inView: false) == .scrolledAway)
        board.expand(first)
        #expect(board.hiddenReason(inView: true) == .covered)
        board.showGrid()
        #expect(board.hiddenReason(inView: true) == nil)
    }

    @Test("A card waits for its picture only while it can be seen, and for its app all along")
    func pictureWait() throws {
        let board = InstanceBoard()
        board.reconcile([app("a", .ios)])
        let ready = try #require(board.cards.first)
        #expect(board.wait(for: ready, inView: true) == .picture)
        #expect(board.wait(for: ready, inView: false) == nil)
        board.expand(ready)
        #expect(board.wait(for: ready, inView: true) == nil)

        let opening = InstanceCard()
        #expect(board.wait(for: opening, inView: true) == .opening)
        #expect(board.wait(for: opening, inView: false) == .opening)
    }

    @Test("The sound menu follows a live app output independently of video support, siblings and host refreshes")
    func soundOutputsByInstance() throws {
        struct Service: SoundOutputServicing {}
        func target(_ key: String, _ ops: [String], _ state: AppInstance.State = .ready) -> DesktopDevice {
            .temporary(AppInstance(
                deviceID: "ios-instance:" + String(repeating: key, count: 32),
                applicationID: "com.example.app", platform: .ios, engine: "appsim", version: "1",
                state: state, operations: ops
            ))
        }
        let directory = SoundOutputDirectory(service: Service())
        let ops = ["get_sound_output", "set_sound_output"]
        let first = target("a", ops)
        let second = target("b", ops)
        let recording = target("c", ["start_video", "start_video.deviceSound"])
        directory.update([first, second, recording, target("d", ["get_sound_output"])])
        let original = try #require(directory[first.id])
        let sibling = try #require(directory[second.id])
        #expect(original !== sibling)
        #expect(directory.controllers.count == 2)
        #expect(directory[recording.id] == nil)
        directory.update([second, first])
        #expect(directory[first.id] === original)
        directory.update([second, target("a", ops, .discarding)])
        #expect(directory[first.id] == nil)
        #expect(directory[second.id] === sibling)
        directory.update([])
        #expect(directory.controllers.isEmpty)
    }

    @Test("App and instance information show only the version fields declared by the build")
    func versionAndBuild() {
        var app = DesktopApplication(id: "com.example.app", name: "Example App", isSystem: false, bundlePath: nil)
        #expect(app.versionAndBuild == nil)
        app.build = "42"
        #expect(app.versionAndBuild == "(42)")
        app.version = "1.0"
        #expect(app.versionAndBuild == "1.0 (42)")
        app.build = nil
        #expect(app.versionAndBuild == "1.0")
    }

    @Test("The port field only grants a single explicit, valid localhost port")
    func localPort() {
        let empty = InstanceLocalPort(text: " ")
        #expect(empty.isValid)
        #expect(empty.value == nil)
        for invalid in ["0", "-1", "+32", "80,81", "65536", "１２３", "http://localhost"] {
            #expect(!InstanceLocalPort(text: invalid).isValid)
        }
        #expect(InstanceLocalPort(text: " 4001 ").value == 4001)
        #expect(InstanceLocalPort(text: "65535").value == 65535)
    }

    @Test("The app can withhold its address without exposing a replay command")
    func privateFlowAddress() async throws {
        let accumulator = NetworkFlowAccumulator()
        let result = await accumulator.ingest(.request(
            flowID: "flow", observedAt: "2026-01-01T12:00:00Z", monotonicNanoseconds: nil,
            method: "GET", url: "urn:trail:redacted", headers: [:], body: nil
        ))
        let flow = try #require(result.flows.first)
        #expect(flow.addressWithheld)
        #expect(flow.url == nil)
        #expect(flow.cURLCommandWithoutBody == nil)
    }

    @Test("An app sample with no host process ID still draws, an unresolved sample does not")
    func instanceHistory() {
        var history = DesktopPerformanceHistory()
        func sample(_ target: DesktopPerformanceTargetSource, generation: UInt64 = 1) -> DesktopPerformanceSample {
            DesktopPerformanceSample(
                deviceID: "ios-instance:" + String(repeating: "d", count: 32),
                sessionID: "session", generation: generation, capturedAt: Date(),
                applicationID: "com.example.app", selectedProcessID: nil, targetSource: target,
                cpuPercent: 12, residentMemoryBytes: 128, diagnosticNote: nil, correlationID: "test"
            )
        }
        #expect(history.append(sample(.unresolved)) == .ignoredMissingProcess)
        #expect(history.append(sample(.application)) == .inserted)
        #expect(history.points.first?.cpuPercent == 12)
        #expect(history.epoch?.processID == nil)
        #expect(history.append(sample(.application, generation: 2)) == .resetAndInserted)
        #expect(history.points.count == 1)
    }

    @Test("The grid and its inspector use symbols available to the app and its native menus")
    func sharedSymbols() {
        let grid = [
            "trail.detached-window", "trail.device-grid", "trail.error", "trail.exit-full-screen",
            "trail.full-screen", "trail.info", "trail.no-app", "trail.power", "trail.record",
            "trail.rotate-landscape-right", "trail.rotate-portrait", "trail.screenshot", "trail.stop",
            "trail.stop-using", "trail.take-over", "trail.usb", "trail.warning",
        ]
        let inspector = InspectorGroup.allCases.map(\.systemImage) + InspectorTool.allCases.map(\.systemImage)
        for symbol in grid + inspector {
            #expect(DeviceSymbol.menuImage(symbol) != nil, "\(symbol) is unavailable")
        }
    }

    @Test("The signature timeout and a failed build check have different recovery guidance")
    func signErrors() {
        let timeout = PresentationError.map(TrailClientError(
            code: .timeout, message: "Signing timed out.", details: [.init(key: "reason", value: "signing_timeout")]
        ))
        let failure = PresentationError.map(TrailClientError(
            code: .applicationNotRunning, message: "Signing failed.", details: [.init(key: "reason", value: "signing_failed")]
        ))
        #expect(timeout.localizationKey.key == "error.instance_signing_timeout")
        #expect(failure.localizationKey.key == "error.instance_signing_failed")
    }

    @Test("A launch refused for its internet or its port says why", arguments: [
        "instance_offline_only", "instance_reserved_port",
    ])
    func refusedLaunch(reason: String) {
        let error = PresentationError.map(TrailClientError(
            code: .capabilityUnavailable, message: "Refused.", details: [.init(key: "reason", value: reason)]
        ))
        #expect(error.localizationKey.key == "error.\(reason)")
    }

    @Test("An app that didn't respond while opening says to try again")
    func launchTimeout() {
        let error = PresentationError.map(TrailClientError(
            code: .timeout, message: "Timed out.", details: [.init(key: "reason", value: "instance_launch_timeout")]
        ))
        #expect(error.localizationKey.key == "error.instance_launch_timeout")
    }

    private func instance(_ platform: DevicePlatform, state: AppInstance.State = .ready) -> DesktopDevice {
        .temporary(AppInstance(
            deviceID: platform.rawValue + "-instance:" + String(repeating: "a", count: 32),
            applicationID: "com.example.app", platform: platform, engine: platform == .ios ? "appsim" : "apksim",
            version: "1", state: state, operations: state == .ready ? ["snapshot", "tap"] : []
        ))
    }

    private func app(_ key: String, _ platform: DevicePlatform, _ bundle: String = "com.example.app") -> AppInstance {
        AppInstance(
            deviceID: platform.rawValue + "-instance:" + String(repeating: key, count: 32),
            applicationID: bundle, platform: platform, engine: platform == .ios ? "appsim" : "apksim",
            version: "1", state: .ready, operations: ["tap", "snapshot"]
        )
    }

    @Test("Numbering belongs to the app and does not move across filters or sibling removals")
    func ordinals() throws {
        let board = InstanceBoard()
        let first = app("a", .ios)
        let second = app("b", .android)
        let other = app("c", .ios, "com.example.other")
        board.reconcile([first, second, other])
        #expect(board.cards.compactMap(\.ordinal) == [1, 1, 1])
        let item = try #require(board.card(deviceID: second.id))
        board.expand(item)
        board.platform = .iOS
        board.constrainSelection()
        #expect(board.focused == nil)
        #expect(board.selection.isEmpty)
        #expect(board.shown.compactMap(\.deviceID) == [first.id, other.id])
        board.platform = .all
        board.applications = [try #require(item.appKey)]
        #expect(board.shown.compactMap(\.deviceID) == [second.id])
        board.applications = [try #require(board.card(deviceID: other.id)?.appKey)]
        #expect(board.shown.compactMap(\.deviceID) == [other.id])
        board.reconcile([other, second, app("d", .ios)])
        board.reveal(second.id)
        #expect(!board.hasFilters)
        #expect(board.single === item)
        #expect(item.ordinal == 1)
        #expect(board.cards.last?.ordinal == 2)
    }

    @Test("The order of a drop survives reversed launch receipts and observations")
    func batchNumbering() throws {
        let board = InstanceBoard()
        let running = app("a", .ios)
        let first = app("b", .ios)
        let second = app("c", .ios)
        let file = URL(filePath: "/tmp/Example.app")
        let builds = [DesktopAppState.OpeningAppBuild(file: file), DesktopAppState.OpeningAppBuild(file: file)]
        board.reconcile([running])
        board.begin(builds)
        board.reconcile([running, second])
        board.received(second, for: builds[1].id)
        board.received(first, for: builds[0].id)
        board.reconcile([second, first, running])
        #expect(board.cards.compactMap(\.deviceID) == [running.id, first.id, second.id])
        #expect(board.cards.compactMap(\.ordinal) == [1, 2, 3])
        #expect(board.cards.suffix(2).map(\.id) == builds.map(\.id))
        board.reconcile([running, second])
        #expect(board.cards.compactMap(\.ordinal) == [1, 3])
    }

    @Test("An app that ends before its opening response never leaves a card waiting")
    func endedBeforeResponse() throws {
        let board = InstanceBoard()
        let builds = (0..<3).map { _ in DesktopAppState.OpeningAppBuild(file: URL(filePath: "/tmp/Example.app")) }
        let gone = app("a", .ios)
        board.begin(builds)
        board.reconcile([gone])
        board.reconcile([])
        #expect(!board.received(gone, for: builds[0].id))
        let failed = try #require(board.card(builds[0].id))
        #expect(!failed.isOpening)
        #expect(failed.error?.localizationKey.key == "error.instance_ended")
        try #require(board.card(builds[1].id)).cancelling = true
        #expect(!board.received(gone, for: builds[1].id))
        #expect(board.card(builds[1].id) == nil)
        board.dismissOpening()
        #expect(board.cards.map(\.id) == [builds[0].id])
    }

    @Test("Selection consumes the first click and only one visible, ready card can receive input")
    func inputSelection() throws {
        let board = InstanceBoard()
        board.reconcile([app("a", .ios), app("b", .android), app("c", .ios)])
        let first = try #require(board.cards.first)
        let last = try #require(board.cards.last)
        #expect(!board.acceptsInput(on: first))
        board.select(first)
        #expect(board.acceptsInput(on: first))
        #expect(!board.acceptsInput(on: last))
        board.select(last, extending: true)
        #expect(board.selected.count == 3)
        #expect(!board.acceptsInput(on: first))
        #expect(!board.acceptsInput(on: last))
        board.select(first, toggling: true)
        #expect(board.selected.count == 2)
        board.expand(last)
        #expect(board.expanded === last)
        #expect(board.acceptsInput(on: last))
        board.showGrid()
        #expect(board.single === last)
        board.reconcile([app("a", .ios)])
        #expect(board.single == nil)
        #expect(!board.acceptsInput(on: last))
        #expect(!board.acceptsInput(on: first))
    }

    @Test("A card's screen keeps its shape inside the card, tall or wide")
    func cardLayout() {
        let bounds = CGSize(width: 240, height: 320)
        #expect(InstanceScreenLayout(geometry: nil).size(in: bounds) == CGSize(width: 320 * 0.46, height: 320))
        let narrow = InstanceScreenLayout(geometry: nil).size(in: CGSize(width: 46, height: 320))
        #expect(abs(narrow.width - 46) < 0.001 && abs(narrow.height - 100) < 0.001)
        // While it turns, the shape follows the hold and not the picture still on screen.
        let phone = MirrorScreenGeometry(
            viewportX: 0, viewportY: 0, viewportWidth: 400, viewportHeight: 800,
            pixelWidth: 800, pixelHeight: 1600, scale: 2, orientation: "portrait", physicalOrientation: "portrait"
        )
        #expect(InstanceScreenLayout(geometry: phone, turns: 1).size(in: bounds) == CGSize(width: 240, height: 120))
        #expect(InstanceScreenLayout(geometry: phone, turns: 0).size(in: bounds) == CGSize(width: 160, height: 320))
    }

    @Test("A device shows only the buttons and app actions it answers to, whatever kind it is")
    func deviceOffers() throws {
        func target(_ platform: DevicePlatform, _ operations: [String]) -> DesktopDevice {
            .temporary(AppInstance(
                deviceID: platform.rawValue + "-instance:" + String(repeating: "a", count: 32),
                applicationID: "com.example.app", platform: platform, engine: "engine",
                version: "1", state: .ready, operations: operations
            ))
        }
        let android = target(.android, ["go_home", "go_back", "launch_app.relaunch"])
        #expect(android.systemButtons == [.home, .back])
        #expect(android.applicationActions == [.relaunch])
        #expect(!android.installsApplications)
        let screen = target(.ios, ["snapshot"])
        #expect(screen.systemButtons.isEmpty)
        #expect(screen.applicationActions.isEmpty)
        let phone = DesktopDevice(
            id: "ios:one", reference: "ios:one", platform: .iOS, name: "Example Phone",
            runtime: "iOS", state: .started, readiness: .notProbed, diagnosticCode: nil
        )
        #expect(phone.systemButtons == [.home, .appSwitcher])
        #expect(phone.applicationActions == ApplicationPillAction.allCases)
        #expect(phone.installsApplications)
    }

    @Test("Capture filters separate identical labels by ID and count the other facet")
    func captureFilterChoices() {
        func sample(_ id: String, _ device: String, _ app: String?) -> DesktopCapture {
            let record = Capture(
                captureID: id, kind: .image, name: "Sample", deviceID: device,
                applicationID: app, phase: .ready, createdAt: Date(), path: "/tmp/example.trailcapture",
                foldable: false, preview: nil, image: nil, video: nil
            )
            return DesktopCapture(
                capture: record, title: "Sample", deviceName: "Phone", applicationName: app == nil ? nil : "Example"
            )
        }
        let a = "com.example.one", b = "com.example.two"
        let entries = [sample("1", "one", a), sample("2", "one", b), sample("3", "two", b), sample("4", "two", nil)]
        let gallery = GalleryModel(library: CaptureLibrary(service: nil))
        gallery.applications = [a]
        gallery.devices = ["two"]
        #expect(gallery.filtered(entries).isEmpty)
        let options = gallery.options(for: entries)
        #expect(options.apps.compactMap(\.subtitle) == [a, b])
        #expect(options.apps.map(\.count) == [0, 1])
        #expect(options.devices.map(\.count) == [1, 0])
        gallery.applications.insert(b)
        #expect(gallery.filtered(entries).map(\.id) == ["3"])
        let both = [sample("5", "ios-simulator:ONE", a), sample("6", "android-emulator:Pixel", a)]
        gallery.clearFilters()
        #expect(gallery.options(for: both).apps.compactMap(\.subtitle) == ["Android · " + a, "iOS · " + a])
        #expect(!gallery.hasFilters)
        #expect(gallery.filtered(entries).count == 4)
    }

    @Test("Temporary targets have an explicit link and never replace automatic device selection")
    func explicitSelection() throws {
        for platform in [DevicePlatform.ios, .android] {
            let device = instance(platform)
            #expect(device.isInstance)
            #expect(!device.isPhysical)
            #expect(device.reference == device.id)
            #expect(device.name == "com.example.app")
            let link = try DesktopDeviceLink(deviceID: device.id)
            #expect(try DesktopDeviceLink(url: link.url).deviceID == device.id)
            #expect(DeviceSelectionIntentPolicy.reconcile(
                preferredID: nil, currentID: nil, devices: [device]
            ) == nil)
            #expect(DeviceSelectionIntentPolicy.reconcile(
                preferredID: device.id, currentID: nil, devices: [device]
            ) == device.id)
            #expect(DeviceSelectionIntentPolicy.reconcile(
                preferredID: device.id, currentID: device.id, devices: []
            ) == nil)
            for invalid in [device.id + "0", device.id.uppercased(), platform.rawValue + "-instance:%61"] {
                #expect(throws: DesktopDeviceLinkError.self) { try DesktopDeviceLink(deviceID: invalid) }
            }
        }
    }

    @Test("A compact screen centers the clock and the app keeps its own status text")
    func compactClock() throws {
        let bar = AppInstance.StatusBar(
            time: "00:00", style: .automatic, tablet: false, height: 20, screenWidth: 375, screenHeight: 667
        )
        #expect(InstanceClock.center(bar) == CGPoint(x: 187.5, y: 10))
        #expect(InstanceClock.fontSize(bar) == 13)
        var result: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 375, 667, kCVPixelFormatType_32BGRA, nil, &result)
        try #require(status == kCVReturnSuccess)
        let picture = try #require(result)
        func paint(_ value: Int32, occupied: Bool = false) throws {
            let locked = CVPixelBufferLockBaseAddress(picture, [])
            try #require(locked == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(picture, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(picture))
            let stride = CVPixelBufferGetBytesPerRow(picture)
            memset(base, value, stride * 667)
            if occupied { memset(base.advanced(by: 10 * stride + 180 * 4), 0, 16 * 4) }
        }
        try paint(0)
        #expect(InstanceClock.ink(for: bar, in: picture) == .light)
        try paint(255)
        #expect(InstanceClock.ink(for: bar, in: picture) == .dark)
        try paint(255, occupied: true)
        #expect(InstanceClock.ink(for: bar, in: picture) == nil)
    }

    @Test("Discard remains available for cleanup without offering system device actions")
    func lifecycle() {
        for platform in [DevicePlatform.ios, .android] {
            for state in [AppInstance.State.ready, .discarding, .cleanupRequired] {
                let device = instance(platform, state: state)
                #expect(!device.enrollmentDrivesDeviceUI)
                #expect(!device.supportsVideoCapture)
                #expect(!device.supportsScreenshot)
                #expect(!device.canPowerOn)
                #expect(!device.canPowerOff)
                #expect(!device.canUse)
                #expect(!device.canStopUsing)
                #expect(!device.canForget)
                #expect(device.canDelete == (state != .discarding))
                #expect(device.allowsWorkspaceSession == (state == .ready))
                #expect(device.isStarted == (state == .ready))
            }
        }
    }
}
