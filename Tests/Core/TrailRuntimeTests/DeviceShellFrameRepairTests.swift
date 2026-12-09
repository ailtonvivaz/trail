import Foundation
import Testing
@testable import TrailRuntime

@Suite("Device shell frame repair contract")
struct DeviceShellFrameRepairTests {
    private let deviceID = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Trail_Pixel_8")
    private let plan = DeviceShellFrameRepairPlan(
        configPath: "/avd/Trail_Pixel_8.avd/config.ini",
        lines: ["skin.dynamic=yes", "skin.name=pixel_8", "skin.path=/sdk/skins/pixel_8"],
        skinPath: "/sdk/skins/pixel_8"
    )

    @Test("An available shell carries neither a repair nor a reason")
    func availableHasNoRepair() throws {
        #expect(throws: TrailError.self) {
            try DeviceShellFrameDiagnosis(deviceID: deviceID, state: .available, repair: plan)
        }
        let available = try DeviceShellFrameDiagnosis(deviceID: deviceID, state: .available)
        #expect(available.repair == nil && available.unrepairableReason == nil)
    }

    @Test("A missing shell carries exactly one of a repair or a reason")
    func missingHasExactlyOne() throws {
        #expect(throws: TrailError.self) {
            try DeviceShellFrameDiagnosis(deviceID: deviceID, state: .skinNotDeclared)
        }
        #expect(throws: TrailError.self) {
            try DeviceShellFrameDiagnosis(
                deviceID: deviceID,
                state: .skinNotDeclared,
                repair: plan,
                unrepairableReason: .skinNotOnThisMac
            )
        }
        let repairable = try DeviceShellFrameDiagnosis(deviceID: deviceID, state: .skinNotDeclared, repair: plan)
        #expect(repairable.repair == plan)
    }

    @Test("A backup is reported exactly when the repair was applied")
    func backupIffApplied() throws {
        let diagnosis = try DeviceShellFrameDiagnosis(deviceID: deviceID, state: .available)
        #expect(throws: TrailError.self) {
            try DeviceShellFrameRepairResult(diagnosis: diagnosis, applied: true, backupPath: nil)
        }
        #expect(throws: TrailError.self) {
            try DeviceShellFrameRepairResult(diagnosis: diagnosis, applied: false, backupPath: "/b")
        }
        let result = try DeviceShellFrameRepairResult(diagnosis: diagnosis, applied: true, backupPath: "/b")
        let decoded = try JSONDecoder().decode(
            DeviceShellFrameRepairResult.self,
            from: JSONEncoder().encode(result)
        )
        #expect(decoded == result)
    }
}
