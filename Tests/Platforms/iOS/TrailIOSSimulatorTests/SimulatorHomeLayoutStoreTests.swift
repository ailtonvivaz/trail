import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

struct SimulatorHomeLayoutStoreTests {
    @Test("Only Apple's widgets go: apps, folders and another app's widget stay")
    func stripsOnlyAppleWidgets() {
        let stripped = SimulatorHomeLayoutStore.strippingAppleWidgets(from: Self.layout)

        let page = stripped.layout["iconLists"] as? [[Any]]
        let first = page?.first ?? []
        #expect(first.compactMap { $0 as? String } == ["com.apple.mobilecal", "com.apple.Preferences"])
        let widgets = first.compactMap { $0 as? [String: Any] }
        #expect(widgets.count == 2)
        #expect(widgets.contains { $0["containerBundleIdentifier"] as? String == "com.example.app" })
        #expect((stripped.layout["today"] as? [Any])?.isEmpty == true)
        #expect(stripped.removed == 5)
    }

    @Test("A stack keeps another app's widget and loses only Apple's")
    func stackLosesOnlyAppleElements() {
        let stripped = SimulatorHomeLayoutStore.strippingAppleWidgets(from: Self.layout)

        let first = (stripped.layout["iconLists"] as? [[Any]])?.first ?? []
        let stack = first.compactMap { $0 as? [String: Any] }.first { $0["elements"] != nil }
        let elements = stack?["elements"] as? [[String: Any]]
        #expect(elements?.count == 1)
        #expect(elements?.first?["containerBundleIdentifier"] as? String == "com.example.app")
    }

    @Test("Counting sees every Apple widget, inside stacks too")
    func countsAppleWidgets() {
        #expect(SimulatorHomeLayoutStore.appleWidgetCount(in: Self.layout) == 5)
    }

    @Test("Nothing changes until the boot applies it, and the original is kept to put back")
    func clearWaitsForTheBootAndKeepsACopy() throws {
        let world = try World()
        defer { world.remove() }
        try world.writeLayout(Self.layout)

        let requested = try world.store.request(.clearAppleWidgets, udid: World.udid)
        #expect(requested.pending == .clearAppleWidgets)
        #expect(requested.appleWidgets == 5)
        #expect(world.store.appleWidgetCount(udid: World.udid) == 5)

        #expect(world.store.applyPending(udid: World.udid) == .clearAppleWidgets)
        let after = world.store.status(udid: World.udid)
        #expect(after.appleWidgets == 0)
        #expect(after.pending == nil)
        #expect(after.canRestore)
    }

    @Test("Restore puts the original layout back, at the next boot")
    func restorePutsTheOriginalBack() throws {
        let world = try World()
        defer { world.remove() }
        try world.writeLayout(Self.layout)
        try world.store.request(.clearAppleWidgets, udid: World.udid)
        world.store.applyPending(udid: World.udid)

        try world.store.request(.restore, udid: World.udid)
        #expect(world.store.appleWidgetCount(udid: World.udid) == 0)
        #expect(world.store.applyPending(udid: World.udid) == .restore)

        let after = world.store.status(udid: World.udid)
        #expect(after.appleWidgets == 5)
        #expect(!after.canRestore)
    }

    @Test("A change taken back before the boot never lands")
    func cancelledChangeNeverLands() throws {
        let world = try World()
        defer { world.remove() }
        try world.writeLayout(Self.layout)
        try world.store.request(.clearAppleWidgets, udid: World.udid)

        let status = try world.store.cancelPending(udid: World.udid)

        #expect(status.pending == nil)
        #expect(world.store.applyPending(udid: World.udid) == nil)
        #expect(world.store.appleWidgetCount(udid: World.udid) == 5)
    }

    @Test("A second clear keeps the copy from before the first one")
    func secondClearKeepsTheFirstCopy() throws {
        let world = try World()
        defer { world.remove() }
        try world.writeLayout(Self.layout)
        try world.store.request(.clearAppleWidgets, udid: World.udid)
        world.store.applyPending(udid: World.udid)
        try world.store.request(.clearAppleWidgets, udid: World.udid)
        world.store.applyPending(udid: World.udid)

        try world.store.request(.restore, udid: World.udid)
        world.store.applyPending(udid: World.udid)

        #expect(world.store.appleWidgetCount(udid: World.udid) == 5)
    }

    @Test("Restoring with nothing saved is refused before anything is recorded")
    func restoreWithoutCopyIsRefused() throws {
        let world = try World()
        defer { world.remove() }
        try world.writeLayout(Self.layout)

        #expect(throws: TrailError.self) { try world.store.request(.restore, udid: World.udid) }
        #expect(world.store.pending(udid: World.udid) == nil)
    }

    @Test("A device that never booted has no layout, which is not zero widgets")
    func noLayoutIsNotZero() throws {
        let world = try World()
        defer { world.remove() }

        #expect(world.store.status(udid: World.udid).appleWidgets == nil)
    }

    // MARK: - Fixtures

    private static var layout: [String: Any] { [
        "iconLists": [[
            appleWidget("com.apple.Maps"),
            [
                "iconType": "custom",
                "gridSize": "small",
                "elements": [
                    ["elementType": "widget", "containerBundleIdentifier": "com.apple.mobilecal"],
                    ["elementType": "widget", "containerBundleIdentifier": "com.apple.news"],
                    ["elementType": "widget", "containerBundleIdentifier": "com.example.app"],
                ],
            ],
            "com.apple.mobilecal",
            [
                "iconType": "custom",
                "elementType": "widget",
                "containerBundleIdentifier": "com.example.app",
            ],
            "com.apple.Preferences",
        ]],
        "today": [appleWidget("com.apple.Batteries"), appleWidget("com.apple.news")],
        "buttonBar": ["com.apple.mobilesafari"],
    ] }

    private static func appleWidget(_ container: String) -> [String: Any] {
        ["iconType": "custom", "elementType": "widget", "containerBundleIdentifier": container]
    }

    private struct World {
        static let udid = "SIM-HOME"
        let root: URL
        let store: SimulatorHomeLayoutStore

        init() throws {
            root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("trail-home-layout-\(UUID().uuidString)", isDirectory: true)
            let devices = root.appendingPathComponent("devices", isDirectory: true)
            store = SimulatorHomeLayoutStore(
                dataDirectory: root.appendingPathComponent("trail", isDirectory: true),
                deviceDataDirectory: { devices.appendingPathComponent($0, isDirectory: true) }
            )
        }

        func writeLayout(_ layout: [String: Any]) throws {
            let springBoard = root
                .appendingPathComponent("devices/\(Self.udid)/Library/SpringBoard", isDirectory: true)
            try FileManager.default.createDirectory(at: springBoard, withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: layout, format: .binary, options: 0)
            try data.write(to: springBoard.appendingPathComponent("IconState.plist"))
            try data.write(to: springBoard.appendingPathComponent("DesiredIconState.plist"))
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }
}
