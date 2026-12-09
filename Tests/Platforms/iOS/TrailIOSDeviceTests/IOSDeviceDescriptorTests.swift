import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("Physical iOS device descriptor mapping")
struct IOSDeviceDescriptorTests {
    private static let udid = "00008130-001A2B3C4D5E6F78"

    private static func present(_ transports: [DeviceTransport] = [.usb]) -> IOSPresentDevice {
        IOSPresentDevice(udid: udid, transports: transports, attachGeneration: 1)
    }

    private static func values(
        name: String? = "Ada's iPhone",
        type: String? = "iPhone18,1",
        version: String? = "27.0.1",
        developerMode: Bool? = true,
        bootSessionID: String? = nil
    ) -> IOSLockdownValues {
        IOSLockdownValues(
            deviceName: name,
            productType: type,
            productVersion: version,
            passwordProtected: true,
            developerModeEnabled: developerMode,
            bootSessionID: bootSessionID
        )
    }

    private static func map(_ outcome: IOSLockdownOutcome, _ transports: [DeviceTransport] = [.usb]) throws
        -> DeviceDescriptor
    {
        try IOSDeviceDescriptorMapper.descriptor(
            present: present(transports),
            outcome: outcome,
            observedMonotonicNanoseconds: 42
        )
    }

    @Test("The model is named from the ProductType as this Mac names it")
    func modelName() throws {
        let descriptor = try Self.map(.values(Self.values(type: "iPhone16,1")))
        #expect(descriptor.hardwareModel == "iPhone16,1")
        #expect(descriptor.modelName == "iPhone 15 Pro")
        #expect(try Self.map(.untrusted).modelName == nil)
        // Every iPhone is Apple's, read or not.
        #expect(descriptor.manufacturer == "Apple")
        #expect(try Self.map(.untrusted).manufacturer == "Apple")
    }

    @Test("A ProductType this Mac does not know has no model name")
    func unknownModel() {
        #expect(IOSDeviceModelName.name(forProductType: "iPhone99,9") == nil)
        #expect(IOSDeviceModelName.name(forProductType: "") == nil)
        #expect(IOSDeviceModelName.name(forProductType: nil) == nil)
    }

    @Test("A slow link keeps the device started and says so in the diagnostic")
    func slowLink() throws {
        let descriptor = try IOSDeviceDescriptorMapper.descriptor(
            present: Self.present(),
            outcome: .values(Self.values()),
            slowLink: true,
            observedMonotonicNanoseconds: 42
        )
        #expect(descriptor.observedState == .started)
        #expect(descriptor.diagnostic?.code == "slow_link")
        // Another diagnostic is not overwritten.
        let locked = try IOSDeviceDescriptorMapper.descriptor(
            present: Self.present(), outcome: .locked, slowLink: true, observedMonotonicNanoseconds: 42
        )
        #expect(locked.diagnostic?.code == PhysicalDeviceDiagnostic.requiresUnlock.rawValue)
    }

    @Test("A paired phone with Developer Mode on is a started physical iOS device")
    func ready() throws {
        let descriptor = try Self.map(.values(Self.values()))
        #expect(descriptor.deviceID.rawValue == "ios-device:\(Self.udid)")
        #expect(descriptor.platform == .iOS)
        #expect(descriptor.environment == .physical)
        #expect(descriptor.name == "Ada's iPhone")
        #expect(descriptor.runtime == "iOS 27.0.1")
        #expect(descriptor.hardwareModel == "iPhone18,1")
        #expect(descriptor.observedState == .started)
        #expect(descriptor.diagnostic == nil)
        #expect(descriptor.physicalConnection?.transports == [.usb])
        #expect(descriptor.physicalConnection?.hardwareModel == "iPhone18,1")
    }

    @Test("The boot identity is lockdown's BootSessionID when read, else the usbmuxd attach generation")
    func bootIdentity() throws {
        let withSession = try Self.map(.values(Self.values(bootSessionID: "BD8DDF20-AAAA")))
        #expect(withSession.bootIdentity == "BD8DDF20-AAAA")
        let rebooted = try Self.map(.values(Self.values(bootSessionID: "58ADB565-BBBB")))
        #expect(rebooted.bootIdentity == "58ADB565-BBBB")
        #expect(rebooted.bootIdentity != withSession.bootIdentity)

        let absent = try Self.map(.values(Self.values()))
        #expect(absent.bootIdentity == "usbmuxd-attach-1")
        let empty = try Self.map(.values(Self.values(bootSessionID: "")))
        #expect(empty.bootIdentity == "usbmuxd-attach-1")
    }

    @Test("Developer Mode unknown (nil) is not a diagnostic")
    func developerModeUnknown() throws {
        let descriptor = try Self.map(.values(Self.values(developerMode: nil)))
        #expect(descriptor.observedState == .started)
    }

    @Test("A phone that does not trust this Mac is unavailable with device_untrusted")
    func untrusted() throws {
        let descriptor = try Self.map(.untrusted)
        #expect(descriptor.observedState == .unavailable)
        #expect(descriptor.diagnostic?.code == PhysicalDeviceDiagnostic.deviceUntrusted.rawValue)
        #expect(descriptor.name == Self.udid)
    }

    @Test("A locked phone is unavailable with requires_unlock")
    func locked() throws {
        let descriptor = try Self.map(.locked)
        #expect(descriptor.observedState == .unavailable)
        #expect(descriptor.diagnostic?.code == PhysicalDeviceDiagnostic.requiresUnlock.rawValue)
    }

    @Test("Developer Mode off is developer_mode_disabled")
    func developerModeOff() throws {
        let descriptor = try Self.map(.values(Self.values(developerMode: false)))
        #expect(descriptor.observedState == .unavailable)
        #expect(descriptor.diagnostic?.code == PhysicalDeviceDiagnostic.developerModeDisabled.rawValue)
    }

    @Test("iOS below 26 is os_version_unsupported, and that wins over Developer Mode")
    func oldOS() throws {
        let descriptor = try Self.map(.values(Self.values(version: "16.7", developerMode: false)))
        #expect(descriptor.observedState == .unavailable)
        #expect(descriptor.diagnostic?.code == PhysicalDeviceDiagnostic.osVersionUnsupported.rawValue)
        #expect(descriptor.runtime == "iOS 16.7")
        #expect(try Self.map(.values(Self.values(version: "26.7.3"))).observedState == .started)
        #expect(try Self.map(.values(Self.values(version: "27.0"))).observedState == .started)
    }

    @Test("The name falls back to the hardware model, then to the UDID")
    func nameFallbacks() throws {
        #expect(try Self.map(.values(Self.values(name: nil))).name == "iPhone18,1")
        #expect(try Self.map(.values(Self.values(name: "", type: nil))).name == Self.udid)
    }

    @Test("An unreadable lockdown is unknown with a diagnostic carrying the cause")
    func unreadable() throws {
        let descriptor = try Self.map(.unreadable("timed out"))
        #expect(descriptor.observedState == .unknown)
        #expect(descriptor.diagnostic?.code == IOSDeviceDescriptorMapper.lockdownUnreadableCode)
        #expect(descriptor.diagnostic?.fields.first?.value == "timed out")
        #expect(descriptor.physicalConnection?.hardwareModel == "unknown")
        #expect(descriptor.hardwareModel == nil)
    }

    @Test("Transports come from the registry: usb preferred, network alone is active network")
    func transports() throws {
        let both = try Self.map(.values(Self.values()), [.network, .usb])
        #expect(both.physicalConnection?.transports == [.usb, .network])
        #expect(both.physicalConnection?.activeTransport == .usb)
        let wifi = try Self.map(.values(Self.values()), [.network])
        #expect(wifi.physicalConnection?.activeTransport == .network)
    }

    @Test("The lockdown JSON of the Rust library decodes values and failure kinds")
    func lockdownJSON() throws {
        let ok = Data(#"""
        {"ok":true,"values":{"DeviceName":"X","ProductType":"iPhone18,1","ProductVersion":"27.0",
        "PasswordProtected":true,"DeveloperModeStatus":null},"error":null}
        """#.utf8)
        let values = try IOSLockdownJSON.decode(ok)
        #expect(values.deviceName == "X")
        #expect(values.passwordProtected == true)
        #expect(values.developerModeEnabled == nil)

        func failure(_ kind: String) -> Data {
            Data(#"{"ok":false,"values":null,"error":{"kind":"\#(kind)","message":"m"}}"#.utf8)
        }
        #expect(throws: IOSLockdownFailure.untrusted("m")) { try IOSLockdownJSON.decode(failure("untrusted")) }
        #expect(throws: IOSLockdownFailure.locked("m")) { try IOSLockdownJSON.decode(failure("locked")) }
        #expect(throws: IOSLockdownFailure.notFound("m")) { try IOSLockdownJSON.decode(failure("not_found")) }
        #expect(throws: IOSLockdownFailure.other("m")) { try IOSLockdownJSON.decode(failure("other")) }
        #expect(throws: IOSLockdownFailure.self) { try IOSLockdownJSON.decode(Data("nope".utf8)) }
    }

    @Test("The lockdown JSON carries BootSessionID, Language and Locale; absent ones are nil")
    func lockdownJSONBootAndRegional() throws {
        let full = Data(#"""
        {"ok":true,"values":{"DeviceName":"X","ProductType":"iPhone18,1","ProductVersion":"27.0",
        "PasswordProtected":true,"DeveloperModeStatus":true,"BootSessionID":"AB-1","Language":"pt-BR","Locale":"pt_BR"},"error":null}
        """#.utf8)
        let values = try IOSLockdownJSON.decode(full)
        #expect(values.bootSessionID == "AB-1")
        #expect(values.language == "pt-BR")
        #expect(values.locale == "pt_BR")
        let bare = Data(#"""
        {"ok":true,"values":{"DeviceName":"X","ProductType":null,"ProductVersion":null,
        "PasswordProtected":null,"DeveloperModeStatus":null,"BootSessionID":null,"Language":null,"Locale":null},"error":null}
        """#.utf8)
        let none = try IOSLockdownJSON.decode(bare)
        #expect(none.bootSessionID == nil && none.language == nil && none.locale == nil)
    }

    @Test("The DDI status JSON decodes status and failure kinds")
    func ddiStatusJSON() throws {
        let ok = Data(#"{"ok":true,"mounted":true,"developerMode":null,"error":null}"#.utf8)
        #expect(try IOSDDIStatusJSON.decode(ok) == IOSDDIStatus(mounted: true, developerModeEnabled: nil))
        let off = Data(#"{"ok":true,"mounted":false,"developerMode":false,"error":null}"#.utf8)
        #expect(try IOSDDIStatusJSON.decode(off) == IOSDDIStatus(mounted: false, developerModeEnabled: false))
        let locked = Data(#"{"ok":false,"mounted":null,"developerMode":null,"error":{"kind":"locked","message":"m"}}"#.utf8)
        #expect(throws: IOSLockdownFailure.locked("m")) { try IOSDDIStatusJSON.decode(locked) }
        #expect(throws: IOSLockdownFailure.self) { try IOSDDIStatusJSON.decode(Data("nope".utf8)) }
    }
}
