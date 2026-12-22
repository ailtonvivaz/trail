import AppKit
import Foundation
import Testing
@testable import TrailDesktop

@Suite("Menu bar item")
struct MenuBarPresentationTests {
    private static let identity = DesktopDaemonIdentity(
        bootID: "boot",
        processID: 1,
        baseURL: URL(string: "http://127.0.0.1:1")!,
        protocolVersion: "0.1"
    )

    @Test("Ready: no status line, devices split into started and other, no Reconnect")
    func ready() {
        let presentation = MenuBarPresentation(
            daemon: .running(Self.identity),
            phase: .ready,
            devices: [
                Self.device("ios:on", .started),
                Self.device("ios:off", .stopped),
                Self.device("android:boot", .transitioning),
                Self.device("android:gone", .unavailable),
            ],
            detachedDeviceIDs: ["ios:on"]
        )
        #expect(presentation.icon == .ready)
        #expect(presentation.status == nil)
        #expect(presentation.showsDevices)
        #expect(presentation.startedDevices.map(\.id) == ["ios:on", "android:boot"])
        #expect(presentation.otherDevices.map(\.id) == ["ios:off", "android:gone"])
        #expect(presentation.startedDevices.first?.isDetached == true)
        #expect(presentation.startedDevices.last?.isTransitioning == true)
        #expect(presentation.otherDevices.map(\.canStart) == [true, false])
        #expect(!presentation.offersReconnect)
    }

    @Test("Starting: dimmed icon, status line, no devices, no Reconnect")
    func starting() {
        for daemon in [DaemonPresentationState.idle, .starting] {
            let presentation = MenuBarPresentation(
                daemon: daemon, phase: .probing, devices: [Self.device("ios:on", .started)], detachedDeviceIDs: []
            )
            #expect(presentation.icon == .dimmed)
            #expect(presentation.status?.key == "runtime.status.checking")
            #expect(!presentation.showsDevices)
            #expect(presentation.startedDevices.isEmpty && presentation.otherDevices.isEmpty)
            #expect(!presentation.offersReconnect)
        }
    }

    @Test("Failed: the badge icon and Reconnect")
    func failed() {
        let error = PresentationError(kind: .daemon, localizationKey: "error.daemon_unavailable", technicalCode: "x", retryable: true)
        let presentation = MenuBarPresentation(
            daemon: .failed(error), phase: .failed(error), devices: [], detachedDeviceIDs: []
        )
        #expect(presentation.icon == .failed)
        #expect(presentation.icon.symbolName == "trail.signpost.badge.exclamationmark")
        #expect(presentation.status?.key == "runtime.status.unavailable")
        #expect(presentation.offersReconnect)
    }

    @Test("A scheduled retry: no stale devices even while the daemon reads running; Reconnect")
    func retrying() {
        let error = PresentationError(kind: .timeout, localizationKey: "error.timeout", technicalCode: "x", retryable: true)
        let retry = DesktopBootstrapRetry(error: error, attempt: 1, retryAt: .now)
        let presentation = MenuBarPresentation(
            daemon: .running(Self.identity), phase: .retrying(retry),
            devices: [Self.device("ios:on", .started)], detachedDeviceIDs: []
        )
        #expect(presentation.icon == .dimmed)
        #expect(presentation.status?.key == "runtime.status.reconnecting")
        #expect(!presentation.showsDevices && presentation.startedDevices.isEmpty)
        #expect(presentation.offersReconnect)
    }

    @Test("Quitting: pulsing icon, \"Quitting Trail…\", no devices, nothing else to do")
    func quitting() {
        let presentation = MenuBarPresentation(
            daemon: .running(Self.identity), phase: .ready, quitting: true,
            devices: [Self.device("ios:on", .started)], detachedDeviceIDs: []
        )
        #expect(presentation.icon == .quitting)
        #expect(presentation.isQuitting)
        #expect(presentation.status?.key == "menubar.quitting")
        #expect(!presentation.showsDevices && !presentation.offersReconnect)

        let devices = MenuBarPresentation(
            daemon: .running(Self.identity), phase: .ready, quitting: true, shuttingDownDevices: true,
            devices: [], detachedDeviceIDs: []
        )
        #expect(devices.status?.key == "menubar.quitting.devices")

        let waiting = MenuBarPresentation(
            daemon: .running(Self.identity), phase: .ready, quitting: true, shuttingDownDevices: true,
            shuttingDownDeviceNames: ["Pixel 9", "iPhone 16"], devices: [], detachedDeviceIDs: []
        )
        #expect(waiting.shuttingDownDeviceNames == ["Pixel 9", "iPhone 16"])
        #expect(presentation.shuttingDownDeviceNames.isEmpty)
    }

    @Test("Dock only while a content window is open; a minimized one counts, a closing one does not, a hidden app keeps it")
    func dockPolicy() {
        func window(closing: Bool = false, main: Bool = true, visible: Bool = true, minimized: Bool = false) -> AppPresencePolicy.Window {
            AppPresencePolicy.Window(isClosing: closing, canBecomeMain: main, isVisible: visible, isMiniaturized: minimized)
        }
        #expect(AppPresencePolicy.policy(for: []) == .accessory)
        #expect(AppPresencePolicy.policy(for: [window()]) == .regular)
        #expect(AppPresencePolicy.policy(for: [window(closing: true)]) == .accessory)
        #expect(AppPresencePolicy.policy(for: [window(visible: false, minimized: true)]) == .regular)
        #expect(AppPresencePolicy.policy(for: [window(main: false)]) == .accessory)
        #expect(AppPresencePolicy.policy(for: [window(visible: false)]) == .accessory)
        #expect(AppPresencePolicy.policy(for: [window(visible: false)], appIsHidden: true) == .regular)
        #expect(AppPresencePolicy.policy(for: [], appIsHidden: true) == .regular)
    }

    @Test("The Dock icon comes back at once and leaves only after the grace, so a quick close and reopen never flips it")
    func dockPolicyStep() {
        #expect(AppPresencePolicy.step(current: .accessory, wanted: .regular) == .applyNow(.regular))
        #expect(AppPresencePolicy.step(current: .regular, wanted: .accessory) == .confirmAfterGrace)
        #expect(AppPresencePolicy.step(current: .regular, wanted: .regular) == .keep)
        #expect(AppPresencePolicy.step(current: .accessory, wanted: .accessory) == .keep)
        #expect(AppPresencePolicy.accessoryGrace > 0)
    }

    @Test("Continue Setup… is offered while onboarding is pending, never once done or while quitting")
    func continueSetup() {
        func presentation(completed: Bool, quitting: Bool = false) -> MenuBarPresentation {
            MenuBarPresentation(
                daemon: .running(Self.identity), phase: .ready, quitting: quitting,
                devices: [], detachedDeviceIDs: [], onboardingCompleted: completed
            )
        }
        #expect(presentation(completed: false).offersContinueSetup)
        #expect(!presentation(completed: true).offersContinueSetup)
        #expect(!presentation(completed: false, quitting: true).offersContinueSetup)
        // The default keeps every other test's menu as it was.
        #expect(!MenuBarPresentation(
            daemon: .running(Self.identity), phase: .ready, devices: [], detachedDeviceIDs: []
        ).offersContinueSetup)
    }

    @Test("Menu bar images: template, as tall as the bar, with the drawing clear of the top and bottom edges")
    func barImagesFit() throws {
        let thickness: CGFloat = 22
        for icon in [MenuBarPresentation.Icon.ready, .failed] {
            let image = try #require(icon.barImage(thickness: thickness), "\(icon.symbolName)")
            #expect(image.isTemplate)
            #expect(image.size.height == thickness)

            let scale = 2
            let width = Int(image.size.width.rounded(.up)) * scale
            let height = Int(thickness) * scale
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0
            ))
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()

            func inkRows() -> [Int] {
                (0..<height).filter { row in
                    (0..<width).contains { (bitmap.colorAt(x: $0, y: row)?.alphaComponent ?? 0) > 0.05 }
                }
            }
            let rows = inkRows()
            let first = try #require(rows.first, "\(icon.symbolName) draws nothing")
            let last = try #require(rows.last)
            #expect(first > 0 && last < height - 1, "\(icon.symbolName) touches the bar's edge")
            // Centered in the bar, within a pixel.
            #expect(abs(first - (height - 1 - last)) <= scale * 2, "\(icon.symbolName) is off center")
        }
    }

    private static func device(_ id: String, _ state: DesktopDeviceState) -> DesktopDevice {
        DesktopDevice(
            id: id,
            reference: id,
            platform: id.hasPrefix("ios") ? .iOS : .android,
            name: id,
            runtime: "OS 1",
            state: state,
            readiness: .notProbed,
            diagnosticCode: nil
        )
    }
}
