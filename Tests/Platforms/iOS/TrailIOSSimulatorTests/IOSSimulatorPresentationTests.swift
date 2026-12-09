import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("Showing a device needs Simulator, which only Xcode 26 ships")
struct IOSSimulatorPresentationHostTests {
    private static func toolchain(_ bundle: String, version: String) -> IOSSimulatorToolchain {
        IOSSimulatorToolchain(
            developerDirectory: "\(bundle)/Contents/Developer",
            xcodeVersion: version,
            xcodeBuildVersion: nil,
            version: IOSSimulatorVersion(version)!,
            simulatorKitPath: "\(bundle)/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            selection: .xcodeSelect
        )
    }

    private static let xcode27 = toolchain("/Applications/Xcode-27.app", version: "27.2")
    private static let xcode26 = toolchain("/Applications/Xcode-26.app", version: "26.2")

    @Test("Xcode 26 ships Simulator, so showing a device is allowed")
    func acceptsXcode26() throws {
        try IOSSimulatorAdapter.requireSimulatorApplication(
            in: Self.xcode26,
            fileExists: { $0 == Self.xcode26.simulatorApplicationPath }
        )
    }

    /// Trail does not fall back to Device Hub: attaching it disconnects the legacy HID input
    /// surface, and Trail's own mirror is how a device is watched.
    @Test("Xcode 27 dropped Simulator, and the refusal is typed and names the Xcode")
    func refusesXcode27() {
        do {
            try IOSSimulatorAdapter.requireSimulatorApplication(
                in: Self.xcode27,
                fileExists: { _ in false }
            )
            Issue.record("expected a typed refusal")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(error.message.contains("Simulator was dropped in Xcode 27"))
            #expect(error.message.contains("27.2"))
        } catch {
            Issue.record("expected a TrailError, got \(error)")
        }
    }

    @Test("Simulator lives under the developer directory, not beside it")
    func pathLayout() {
        #expect(Self.xcode26.simulatorApplicationPath
            == "/Applications/Xcode-26.app/Contents/Developer/Applications/Simulator.app")
    }
}

@Suite("What the guest ships decides the route")
struct IOSSimulatorGuestServicesTests {
    private static func services(
        present: Set<IOSSimulatorGuestServices.Service>,
        coreSimulatorVersion: String?
    ) -> IOSSimulatorGuestServices {
        IOSSimulatorGuestServices(
            fileExists: { path in
                present.contains { IOSSimulatorGuestServices.path(of: $0) == path }
            },
            readPropertyList: { path in
                guard path == IOSSimulatorGuestServices.coreSimulatorInfoPath,
                      let coreSimulatorVersion
                else { return nil }
                return ["CFBundleShortVersionString": coreSimulatorVersion]
            }
        )
    }

    @Test("An Xcode 27 host ships the whole dt* family")
    func xcode27Host() {
        let services = Self.services(
            present: Set(IOSSimulatorGuestServices.Service.allCases),
            coreSimulatorVersion: "1174.20"
        )
        #expect(services.availability(of: .digitizer) == .available)
        #expect(services.availability(of: .pasteboard) == .available)
        #expect(services.hasCoreDeviceServices)
    }

    @Test("An Xcode 26 host ships none of it")
    func xcode26Host() {
        let services = Self.services(present: [], coreSimulatorVersion: "1051.17.7")
        #expect(services.availability(of: .digitizer) == .missing)
        #expect(services.availability(of: .pasteboard) == .missing)
        #expect(!services.hasCoreDeviceServices)
    }
}
