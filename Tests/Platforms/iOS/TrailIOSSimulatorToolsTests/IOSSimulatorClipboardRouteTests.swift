import Testing
import TrailIOSSimulator
@testable import TrailIOSSimulatorTools

@Suite("How the clipboard reaches the guest")
struct IOSSimulatorClipboardRouteTests {
    private static func services(
        pasteboard: Bool,
        coreSimulatorVersion: String
    ) -> IOSSimulatorGuestServices {
        IOSSimulatorGuestServices(
            fileExists: { path in
                pasteboard && path == IOSSimulatorGuestServices.path(of: .pasteboard)
            },
            readPropertyList: { path in
                guard path == IOSSimulatorGuestServices.coreSimulatorInfoPath else { return nil }
                return ["CFBundleShortVersionString": coreSimulatorVersion]
            }
        )
    }

    @Test("devicectl only where the guest has dtpasteboardd")
    func devicectlWhereTheServiceExists() {
        #expect(IOSSimulatorToolsProvider.clipboardRoute(
            services: Self.services(pasteboard: true, coreSimulatorVersion: "1174.20")
        ) == .devicectl)
    }

    @Test("Without the guest service the pre-CoreDevice simctl route carries it")
    func simctlWithoutTheService() {
        // Xcode 26's devicectl does list simulators, so the binary being there proves nothing;
        // `devicectl device pasteboard` talks to dtpasteboardd, which Xcode 26 never installs.
        #expect(IOSSimulatorToolsProvider.clipboardRoute(
            services: Self.services(pasteboard: false, coreSimulatorVersion: "1051.17.7")
        ) == .simctl)
    }

    @Test("A guest service under a CoreSimulator that predates it is not trusted")
    func staleCoreSimulator() {
        #expect(IOSSimulatorToolsProvider.clipboardRoute(
            services: Self.services(pasteboard: true, coreSimulatorVersion: "1051.17.7")
        ) == .simctl)
    }
}
