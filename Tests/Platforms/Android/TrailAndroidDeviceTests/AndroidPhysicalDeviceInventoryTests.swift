import Foundation
import Testing
import TrailAndroidADB
import TrailRuntime

@testable import TrailAndroidDevice

@Suite("Android physical device inventory")
struct AndroidPhysicalDeviceInventoryTests {
    private static let moto = AndroidDeviceIdentity(
        serialNumber: "TESTSERIAL01",
        manufacturer: "motorola",
        model: "moto g54 5G",
        releaseVersion: "15",
        sdkLevel: 35
    )

    private func entries(_ text: String) -> [ADBDeviceEntry] { ADBDeviceListParser.parse(text) }

    @Test("USB and Wi‑Fi transports of one ro.serialno are one device, USB active")
    func joinsTransportsBySerialNumber() throws {
        let devices = AndroidPhysicalDeviceInventory.observe(
            entries: entries("""
            TESTSERIAL01             device usb:1245184X model:moto_g54_5G transport_id:55
            192.0.2.116:43007   device model:moto_g54_5G transport_id:56
            emulator-5554          device model:sdk_gphone64_arm64 transport_id:43
            """),
            identities: ["TESTSERIAL01": Self.moto, "192.0.2.116:43007": Self.moto]
        )
        let device = try #require(devices.first)
        #expect(devices.count == 1)
        #expect(device.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(device.routes.map(\.transport) == [.usb, .network])
        #expect(device.activeRoute?.adbSerial == "TESTSERIAL01")
        let connection = try #require(device.connection)
        #expect(connection.transports == [.usb, .network])
        #expect(connection.activeTransport == .usb)
        #expect(connection.hardwareModel == "moto g54 5G")
        #expect(device.diagnostic == nil)
    }

    @Test("After unplugging USB the same device stays, now on Wi‑Fi")
    func keepsIdentityWhenUSBLeaves() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("192.0.2.116:43007 device model:moto_g54_5G transport_id:56"),
            identities: ["192.0.2.116:43007": Self.moto]
        ).first)
        #expect(device.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(device.activeRoute?.transport == .network)
    }

    @Test("An unauthorized USB device is present, untrusted, identified by its USB serial")
    func reportsUntrusted() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("TESTSERIAL01 unauthorized usb:1245184X transport_id:44"),
            identities: [:]
        ).first)
        #expect(device.deviceID.rawValue == "android-device:TESTSERIAL01")
        #expect(device.activeRoute == nil)
        #expect(device.connection == nil)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(device.model == nil)
    }

    @Test("An offline route is a disconnected device")
    func reportsOffline() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("TESTSERIAL01 offline usb:1245184X transport_id:53"),
            identities: [:]
        ).first)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
    }

    @Test("An mDNS transport is identified by the serial in its instance name before it is read")
    func infersSerialFromMDNS() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp offline transport_id:9"),
            identities: [:]
        ).first)
        #expect(device.serialNumber == "TESTSERIAL01")
        #expect(device.routes.first?.transport == .network)
    }

    @Test("A network address not read yet, emulators, and identities of unusable routes are ignored")
    func ignoresUnidentifiable() {
        let devices = AndroidPhysicalDeviceInventory.observe(
            entries: entries("""
            192.0.2.116:43007 offline transport_id:56
            emulator-5554 device transport_id:43
            """),
            identities: ["192.0.2.116:43007": Self.moto, "emulator-5554": Self.moto]
        )
        #expect(devices.isEmpty)
    }

    @Test("Two different devices stay apart and sort by identity")
    func keepsDevicesApart() {
        let other = AndroidDeviceIdentity(
            serialNumber: "A1B2", manufacturer: "Google", model: "Pixel 10",
            releaseVersion: "17", sdkLevel: 37
        )
        let devices = AndroidPhysicalDeviceInventory.observe(
            entries: entries("""
            TESTSERIAL01 device usb:1 transport_id:1
            A1B2 device usb:2 transport_id:2
            """),
            identities: ["TESTSERIAL01": Self.moto, "A1B2": other]
        )
        #expect(devices.map(\.serialNumber) == ["A1B2", "TESTSERIAL01"])
    }

    @Test("Unauthorized tells the person to allow USB debugging")
    func unauthorizedMessageGuidesUSBDebugging() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("TESTSERIAL01 unauthorized usb:1245184X transport_id:44"),
            identities: [:]
        ).first)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(device.diagnostic?.message == "Unlock the phone and allow USB debugging: check \"Always allow from this computer\", then tap Allow.")
    }

    @Test("no_permissions tells the person to replug or restart adb")
    func noPermissionsMessage() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("TESTSERIAL01 no permissions (user in plugdev group; are your udev rules wrong?); see [http://developer.android.com/tools/device.html] usb:1 transport_id:44"),
            identities: [:]
        ).first)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(device.diagnostic?.message == "The adb server has no permission to use this USB device. Unplug and plug the phone again; if it persists, restart the adb server.")
    }

    @Test("Offline tells the person to check cable or network")
    func offlineMessage() throws {
        let device = try #require(AndroidPhysicalDeviceInventory.observe(
            entries: entries("TESTSERIAL01 offline usb:1 transport_id:44"),
            identities: [:]
        ).first)
        #expect(device.diagnostic?.code == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
        #expect(device.diagnostic?.message == "The phone is not answering over adb. Check the cable or the Wi-Fi network; Trail reconnects on its own.")
    }
}
