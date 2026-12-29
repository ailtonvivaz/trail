import Foundation
import Testing
@testable import TrailDesktop

@Suite("Inspector tools a device offers")
struct InspectorNavigationTests {
    @MainActor
    @Test("Push opens in Simulate and stays visible to explain device restrictions")
    func pushNavigation() {
        #expect(InspectorTool.push.group == .simulate)
        #expect(InspectorTool.push.capabilityIDs.isEmpty)
        let navigation = makeNavigation()
        navigation.switchDevice(to: "A") { _ in true }
        navigation.select(.push)
        navigation.switchDevice(to: "B") { _ in true }
        navigation.switchDevice(to: "A") { _ in true }
        #expect(navigation.group == .simulate)
        #expect(navigation.tool == .push)
    }

    @Test("A physical device without a proxy channel still offers Network for a React Native app")
    func networkFromJavaScript() {
        #expect(InspectorGroup.offers(.network, hiddenByDevice: true, javaScriptNetwork: true))
        #expect(!InspectorGroup.offers(.network, hiddenByDevice: true, javaScriptNetwork: false))
        #expect(InspectorGroup.offers(.network, hiddenByDevice: false, javaScriptNetwork: false))
        // Only Network reads the app's JavaScript; another hidden tool stays hidden.
        #expect(!InspectorGroup.offers(.camera, hiddenByDevice: true, javaScriptNetwork: true))
    }

    @MainActor
    private func makeNavigation() -> InspectorNavigation {
        let defaults = UserDefaults(suiteName: "InspectorNavigationTests.\(UUID().uuidString)")!
        return InspectorNavigation(defaults: defaults)
    }

    @MainActor
    @Test("A device seen for the first time opens on Device > Info")
    func firstDeviceOpensInfo() {
        let navigation = makeNavigation()
        navigation.select(.camera)
        navigation.switchDevice(to: "A") { _ in true }
        #expect(navigation.tool == .info)
        #expect(navigation.group == .device)
        #expect(navigation.deviceID == "A")
    }

    @MainActor
    @Test("Each device remembers its own last tool")
    func perDeviceMemory() {
        let navigation = makeNavigation()
        navigation.switchDevice(to: "A") { _ in true }
        navigation.select(.camera)
        navigation.switchDevice(to: "B") { _ in true }
        #expect(navigation.tool == .info)
        navigation.select(.logs)
        navigation.switchDevice(to: "A") { _ in true }
        #expect(navigation.tool == .camera)
        #expect(navigation.group == .simulate)
        navigation.switchDevice(to: "B") { _ in true }
        #expect(navigation.tool == .logs)
    }

    @MainActor
    @Test("A remembered tool the device does not offer falls back to Info")
    func rememberedToolNotOffered() {
        let navigation = makeNavigation()
        navigation.switchDevice(to: "A") { _ in true }
        navigation.select(.camera)
        navigation.switchDevice(to: "B") { _ in true }
        navigation.switchDevice(to: "A") { $0 != .camera }
        #expect(navigation.tool == .info)
    }

    @MainActor
    @Test("The per-device memory survives a relaunch")
    func memoryPersists() {
        let defaults = UserDefaults(suiteName: "InspectorNavigationTests.\(UUID().uuidString)")!
        let first = InspectorNavigation(defaults: defaults)
        first.switchDevice(to: "A") { _ in true }
        first.select(.network)
        let second = InspectorNavigation(defaults: defaults)
        #expect(second.rememberedTool(for: "A") == .network)
        second.switchDevice(to: "A") { _ in true }
        #expect(second.tool == .network)
    }

    @Test("The device kind decides availability before any report")
    func staticTable() {
        let physicalPhone = DeviceToolKind(platform: .iOS, isPhysical: true)
        #expect(physicalPhone == .iOSDevice)
        #expect(physicalPhone.unsupportedCapabilities.isSuperset(of: ["camera", "permissions", "network", "appData", "microphone"]))
        #expect(DeviceToolKind(platform: .iOS, isPhysical: false).unsupportedCapabilities.isEmpty)
        // The microphone is simulated on the iOS Simulator and the Android Emulator.
        #expect(DeviceToolKind(platform: .android, isPhysical: false).unsupportedCapabilities.isEmpty)
        let androidDevice = DeviceToolKind(platform: .android, isPhysical: true)
        #expect(androidDevice.unsupportedCapabilities == ["camera", "network", "microphone"])
    }
}
