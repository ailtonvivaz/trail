import Testing

@testable import TrailAndroidShared

@Suite("Android launcher settle probe")
struct AndroidLauncherSettleProbeTests {
    @Test("Reads the Home package from a brief resolve-activity answer")
    func homePackage() {
        let output = "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=true\n"
            + "com.google.android.apps.nexuslauncher/.NexusLauncherActivity\n"
        #expect(
            AndroidLauncherSettleProbe.homePackage(from: output)
                == "com.google.android.apps.nexuslauncher"
        )
        #expect(AndroidLauncherSettleProbe.homePackage(from: "No activity found\n") == nil)
    }

    @Test("Reads the resumed package from both dump forms")
    func resumedPackage() {
        let top = "  topResumedActivity=ActivityRecord{1a2b u0 com.android.settings/.Settings t5}\n"
        let legacy = "  mResumedActivity: ActivityRecord{1a2b u0 com.example.app/.Main t7}\n"
        #expect(AndroidLauncherSettleProbe.resumedPackage(from: top) == "com.android.settings")
        #expect(AndroidLauncherSettleProbe.resumedPackage(from: legacy) == "com.example.app")
        #expect(AndroidLauncherSettleProbe.resumedPackage(from: "") == nil)
    }
}
