import Testing
@testable import TrailIOSSimulator

struct AppleWidgetMeterTests {
    @Test("Only Apple's widget extensions count; the app's own widget and other extensions do not")
    func sumsAppleWidgetExtensionsOnly() {
        let identities: [String: (point: String, bundleID: String)] = [
            "/maps": (AppleWidgetMeter.extensionPoint, "com.apple.Maps.GeneralMapsWidget"),
            "/news": (AppleWidgetMeter.extensionPoint, "com.apple.news.widget"),
            "/exampleapp": (AppleWidgetMeter.extensionPoint, "com.example.app.widget"),
            "/poster": (PosterGalleryReaper.extensionPoint, "com.apple.PridePoster"),
        ]
        let meter = AppleWidgetMeter(
            processes: { _ in
                [
                    LaunchdSimGuestProcess(pid: 1, executablePath: "/maps"),
                    LaunchdSimGuestProcess(pid: 2, executablePath: "/news"),
                    LaunchdSimGuestProcess(pid: 3, executablePath: "/exampleapp"),
                    LaunchdSimGuestProcess(pid: 4, executablePath: "/poster"),
                    LaunchdSimGuestProcess(pid: 5, executablePath: "/SpringBoard"),
                ]
            },
            footprint: { UInt64($0) * 100 },
            identity: { identities[$0] }
        )

        #expect(meter.appleWidgetsFootprint(udid: "SIM") == 300)
    }

    @Test("A device that is down has nothing to measure, which is not zero")
    func downDeviceIsNotZero() {
        let meter = AppleWidgetMeter(processes: { _ in nil }, footprint: { _ in 0 }, identity: { _ in nil })

        #expect(meter.appleWidgetsFootprint(udid: "SIM") == nil)
    }
}
