import Testing
import TrailClient
@testable import TrailCommandLine

@Suite("Trail device frame CLI")
struct TrailDeviceFrameCommandTests {
    private let plan = DeviceShellFrameRepairPlan(
        configPath: "/avd/Trail.avd/config.ini",
        lines: ["skin.dynamic=yes", "skin.name=pixel_8", "skin.path=/sdk/skins/pixel_8"],
        skinPath: "/sdk/skins/pixel_8"
    )

    @Test("frame has diagnose (default) and repair, which writes only with --apply")
    func commandSurface() async throws {
        #expect(try await TrailCommand.asyncParseAsRoot(["devices", "frame"])
            is DeviceFrameDiagnoseCommand)
        let repair = try #require(
            try await TrailCommand.asyncParseAsRoot(["devices", "frame", "repair", "--device", "a"])
                as? DeviceFrameRepairCommand
        )
        #expect(!repair.apply)
        let applied = try #require(
            try await TrailCommand.asyncParseAsRoot(["devices", "frame", "repair", "--apply", "--json"])
                as? DeviceFrameRepairCommand
        )
        #expect(applied.apply && applied.json)
    }

    @Test("an unapplied plan prints the lines and says nothing was written")
    func planLines() {
        let diagnosis = DeviceShellFrameDiagnosis(
            deviceID: "android-emulator:Trail",
            state: .skinNotDeclared,
            hardwareModel: "pixel_8",
            repair: plan
        )
        let report = DeviceShellFrameRepairReport(
            diagnosis: diagnosis,
            applied: false,
            backupPath: nil,
            metadata: .init(protocolVersion: TrailProtocolVersion.current, correlationID: "c")
        )
        let lines = shellFrameRepairLines(report, applyRequested: false)
        #expect(lines.contains("  skin.path=/sdk/skins/pixel_8"))
        #expect(lines.last == "Nothing written. Run again with --apply to write it.")
        #expect(shellFrameAdvisoryLine(diagnosis).hasSuffix(
            "repair: trail devices frame repair --device android-emulator:Trail --apply"
        ))
    }

    @Test("art missing from this Mac is explained, never offered as a repair")
    func unrepairable() {
        let diagnosis = DeviceShellFrameDiagnosis(
            deviceID: "android-emulator:Trail",
            state: .skinNotDeclared,
            hardwareModel: "pixel_8",
            unrepairableReason: .skinNotOnThisMac
        )
        #expect(shellFrameDiagnosisLines(diagnosis).last?.contains("no skin artwork for pixel_8") == true)
        #expect(!shellFrameAdvisoryLine(diagnosis).contains("--apply"))
    }
}
