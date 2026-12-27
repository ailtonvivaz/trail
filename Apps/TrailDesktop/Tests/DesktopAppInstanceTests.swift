import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("App instances in the Desktop")
@MainActor
struct DesktopAppInstanceTests {
    private func instance(_ platform: DevicePlatform, state: AppInstance.State = .ready) -> DesktopDevice {
        .temporary(AppInstance(
            deviceID: platform.rawValue + "-instance:" + String(repeating: "a", count: 32),
            applicationID: "com.example.app", platform: platform, engine: platform == .ios ? "appsim" : "apksim",
            version: "1", state: state, operations: state == .ready ? ["snapshot", "tap"] : []
        ))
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

    @Test("Discard remains available for cleanup without offering system device actions")
    func lifecycle() {
        for platform in [DevicePlatform.ios, .android] {
            for state in [AppInstance.State.ready, .discarding, .cleanupRequired] {
                let device = instance(platform, state: state)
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
