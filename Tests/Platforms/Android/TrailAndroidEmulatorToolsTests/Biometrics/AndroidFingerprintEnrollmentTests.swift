import Testing
@testable import TrailAndroidEmulatorTools
import TrailRuntime

@Suite("Android fingerprint enrollment through Settings")
struct AndroidFingerprintEnrollmentTests {
    private func button(x: Double, y: Double) throws -> ScreenRect {
        try ScreenRect(x: x, y: y, width: 94, height: 50)
    }

    @Test("The intro's primary button is the footer's right-most one, whatever its label says")
    func primaryButtonByPlace() throws {
        // API 36 intro after scrolling: "No thanks" on the left, "I agree" on the right, no ids.
        let buttons = [try button(x: 40, y: 829), try button(x: 296, y: 829)]
        let frame = try #require(AndroidEmulatorToolsProvider.enrollmentPrimaryButtonFrame(amongButtons: buttons))
        #expect(frame.x == 296)
    }

    @Test("A button higher on the screen is not the footer's primary")
    func primaryButtonIgnoresOthers() throws {
        let buttons = [try button(x: 330, y: 400), try button(x: 296, y: 830), try button(x: 40, y: 826)]
        let frame = try #require(AndroidEmulatorToolsProvider.enrollmentPrimaryButtonFrame(amongButtons: buttons))
        #expect(frame.x == 296 && frame.y == 830)
        #expect(AndroidEmulatorToolsProvider.enrollmentPrimaryButtonFrame(amongButtons: []) == nil)
    }

    @Test("Buttons are read by the role the Runner gives them, beside the status bar's nodes")
    func primaryButtonFromRunnerNodes() throws {
        // API 36 intro after MORE, as `trail accessibility tree` reads it.
        let nodes: [(role: String?, enabled: Bool?, frame: ScreenRect?)] = [
            ("StaticText", true, try ScreenRect(x: 16, y: 17, width: 40, height: 16)),
            ("Button", true, try ScreenRect(x: 20, y: 830, width: 96, height: 48)),
            ("Button", true, try ScreenRect(x: 303, y: 830, width: 88, height: 48)),
            ("button", true, try ScreenRect(x: 330, y: 830, width: 40, height: 48)),
        ]
        let frame = try #require(AndroidEmulatorToolsProvider.enrollmentPrimaryButtonFrame(in: nodes))
        #expect(frame.x == 303)
    }

    @Test("The enrollment's root task is found in am stack list, other Settings tasks are not")
    func enrollmentRootTask() {
        let output = """
        RootTask id=40 bounds=[0,0][1080,2400] displayId=0 userId=0
          taskId=40: com.trail.sample/com.trail.sample.MainActivity bounds=[0,0][1080,2400] userId=0 visible=false
        RootTask id=7 bounds=[0,0][1080,2400] displayId=0 userId=0
          taskId=7: com.android.settings/com.android.settings.Settings bounds=[0,0][1080,2400] userId=0 visible=false
        RootTask id=42 bounds=[0,0][1080,2400] displayId=0 userId=0
          taskId=42: com.android.settings/com.android.settings.biometrics.fingerprint.FingerprintEnroll bounds=[0,0][1080,2400] userId=0 visible=true
        """
        #expect(AndroidEmulatorToolsProvider.enrollmentRootTaskID(inStackList: output) == 42)
        #expect(AndroidEmulatorToolsProvider.enrollmentRootTaskID(inStackList: "RootTask id=1\n  taskId=2: launcher/x") == nil)
    }
}
