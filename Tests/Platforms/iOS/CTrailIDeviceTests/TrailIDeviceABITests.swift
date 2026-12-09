import CTrailIDevice
import Foundation
import Testing
import TrailIOSDevice
import TrailIOSDeviceIDevice

@Suite("trail-idevice C ABI (Rust staticlib over the vendored idevice)")
struct TrailIDeviceABITests {
    @Test("The linked library implements the ABI version this package was written for")
    func abiVersionMatches() {
        #expect(trail_idevice_abi_version() == TrailIDeviceLibrary.expectedABIVersion)
    }

    @Test("The build identity names the vendored idevice base")
    func buildIdentityNamesVendor() throws {
        let identity = try #require(trail_idevice_build_identity())
        #expect(String(cString: identity).contains("idevice v0.1.68"))
    }

    @Test("Freeing a null string is a no-op and a null UDID returns null")
    func nullSafety() {
        trail_idevice_string_free(nil)
        trail_idevice_presence_close(nil)
        #expect(trail_idevice_lockdown_values_json(nil, 0) == nil)
    }

    @Test("The device tool functions return NULL and leave their outputs empty for a NULL generation, never crash")
    func toolsNullSafety() {
        #expect(trail_idevice_generation_apps_json(nil, false) == nil)
        #expect(trail_idevice_generation_app_launch_json(nil, "com.example.app", nil, nil, false) == nil)
        #expect(trail_idevice_generation_processes_json(nil) == nil)
        #expect(trail_idevice_generation_process_signal_json(nil, 1, 15) == nil)
        #expect(trail_idevice_generation_app_uninstall_json(nil, "com.example.app") == nil)
        #expect(trail_idevice_generation_file_list_json(nil, "temporary", "", "/") == nil)

        var data: UnsafeMutablePointer<UInt8>?
        var length = 0
        var out: UnsafeMutablePointer<CChar>?
        trail_idevice_generation_app_icon(nil, "com.example.app", 32, &data, &length, &out)
        #expect(data == nil && length == 0 && out == nil)
        trail_idevice_generation_file_pull(nil, "temporary", "", "a", "/tmp/trail-abi-test", 1_024, &out)
        #expect(out == nil)
        trail_idevice_generation_coredevice_invoke(nil, "service", "feature", nil, nil, 0, &data, &length, &out)
        #expect(data == nil && length == 0 && out == nil)
        let channel = trail_idevice_generation_coredevice_stream_open(nil, "service", "feature", nil, 0, nil, nil, &out)
        #expect(channel == nil && out == nil)
        let termination = trail_idevice_generation_process_termination_open(nil, 1, nil, nil, &out)
        #expect(termination == nil && out == nil)
        let notifications = trail_idevice_generation_notifications_open(nil, "[]", nil, nil, &out)
        #expect(notifications == nil && out == nil)
        trail_idevice_channel_close(nil, &out)
        #expect(out == nil)
        trail_idevice_generation_multitouch_json(nil, nil, 0, &out)
        #expect(out == nil)
        trail_idevice_generation_key_chord_json(nil, nil, 0, &out)
        #expect(out == nil)
    }

    @Test("An unknown UDID comes back as a well-formed failure, never a crash (reads usbmuxd only)")
    func unknownUDIDFailsCleanly() async throws {
        let json = try #require(IDeviceLockdownReader.callLibrary(udid: "00000000-0000000000000000"))
        #expect(throws: IOSLockdownFailure.self) { try IOSLockdownJSON.decode(json) }
        do {
            _ = try await IDeviceLockdownReader().readValues(udid: "00000000-0000000000000000", transport: .usb)
            Issue.record("a UDID usbmuxd does not list cannot be read")
        } catch let failure as IOSLockdownFailure {
            // not_found with usbmuxd running; other when usbmuxd is unreachable (CI).
            #expect(failure != .untrusted(failure.message))
        }
    }

    @Test(
        "A paired real device answers lockdown values (read-only; set TRAIL_IDEVICE_TEST_UDID)",
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_IDEVICE_TEST_UDID"] != nil)
    )
    func realDeviceValues() throws {
        let udid = try #require(ProcessInfo.processInfo.environment["TRAIL_IDEVICE_TEST_UDID"])
        let json = try #require(IDeviceLockdownReader.callLibrary(udid: udid))
        if ProcessInfo.processInfo.environment["TRAIL_IDEVICE_TEST_PRINT"] != nil {
            print("LOCKDOWN_JSON", String(decoding: json, as: UTF8.self))
        }
        let values = try IOSLockdownJSON.decode(json)
        #expect(values.productType?.isEmpty == false)
        #expect(values.productVersion?.isEmpty == false)
    }
}
