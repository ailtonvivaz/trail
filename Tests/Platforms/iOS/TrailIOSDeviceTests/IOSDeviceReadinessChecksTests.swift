import Foundation
import Testing
@testable import TrailIOSDevice
import TrailRuntime

@Suite("Physical iOS device Doctor checks (I3-B2)", .timeLimit(.minutes(1)))
struct IOSDeviceReadinessChecksTests {
    private static let phone = IOSPresentDevice(udid: "00008130-AAAA", transports: [.usb, .network], attachGeneration: 1)
    private static let other = IOSPresentDevice(udid: "00008130-BBBB", transports: [.network], attachGeneration: 2)

    private static func values(
        version: String? = "27.0",
        developerMode: Bool? = true,
        name: String? = "Test iPhone"
    ) -> IOSLockdownValues {
        IOSLockdownValues(
            deviceName: name, productType: "iPhone18,1", productVersion: version,
            passwordProtected: true, developerModeEnabled: developerMode
        )
    }

    private static func checks(
        _ lockdown: Result<IOSLockdownValues, any Error>,
        ddi: Result<IOSDDIStatus, any Error>? = .success(IOSDDIStatus(mounted: true, developerModeEnabled: true)),
        wireless: Result<IOSWirelessState, any Error>? = nil,
        transports: [DeviceTransport] = [.usb]
    ) throws -> [String: ReadinessCheck] {
        let device = IOSPresentDevice(udid: "u", transports: transports, attachGeneration: 1)
        let list = try IOSDeviceReadinessChecks.checks(
            device: device,
            readings: .init(lockdown: lockdown, ddi: ddi, hasDDIReader: true, wireless: wireless)
        )
        return Dictionary(uniqueKeysWithValues: list.map { ($0.code, $0) })
    }

    @Test("A ready iPhone passes every check")
    func allPass() throws {
        let checks = try Self.checks(
            .success(Self.values()), wireless: .success(IOSWirelessState(connectionsEnabled: true)), transports: [.usb, .network]
        )
        #expect(checks.values.allSatisfy { $0.status == .passed })
        // No `lock` line: a trusted iPhone answers lockdown while locked, so an answer proves nothing.
        #expect(Set(checks.keys) == ["pairing", "os_version", "developer_mode", "developer_disk_image", "wifi_connections", "transport"])
    }

    @Test("Untrusted lockdown blocks pairing and nothing else is guessed")
    func untrusted() throws {
        let checks = try Self.checks(.failure(IOSLockdownFailure.untrusted("no record")), ddi: nil)
        #expect(checks["pairing"]?.status == .blocked)
        #expect(checks["pairing"]?.diagnostic?.code == "device_untrusted")
        #expect(checks["os_version"] == nil)
        #expect(checks["transport"]?.status == .passed)
    }

    @Test("A locked device needs attention and pairing is unknown")
    func locked() throws {
        let checks = try Self.checks(.failure(IOSLockdownFailure.locked("locked")), ddi: nil)
        #expect(checks["lock"]?.status == .attention)
        #expect(checks["lock"]?.diagnostic?.code == "requires_unlock")
        #expect(checks["pairing"]?.status == .unknown)
    }

    @Test("An unreadable lockdown is unknown")
    func unreadable() throws {
        let checks = try Self.checks(.failure(IOSLockdownFailure.other("boom")), ddi: nil)
        #expect(checks["pairing"]?.status == .unknown)
    }

    @Test("iOS below the minimum is blocked; an unreported version is unknown")
    func osVersion() throws {
        #expect(try Self.checks(.success(Self.values(version: "16.7")))["os_version"]?.status == .blocked)
        #expect(try Self.checks(.success(Self.values(version: "16.7")))["os_version"]?.diagnostic?.code == "os_version_unsupported")
        #expect(try Self.checks(.success(Self.values(version: "26.7.3")))["os_version"]?.status == .passed)
        #expect(try Self.checks(.success(Self.values(version: "27.0.1")))["os_version"]?.status == .passed)
        #expect(try Self.checks(.success(Self.values(version: nil)))["os_version"]?.status == .unknown)
    }

    @Test("Developer Mode off is blocked; unreported falls back to the mounter, then unknown")
    func developerMode() throws {
        #expect(try Self.checks(.success(Self.values(developerMode: false)))["developer_mode"]?.status == .blocked)
        #expect(try Self.checks(.success(Self.values(developerMode: nil)))["developer_mode"]?.status == .passed)
        #expect(try Self.checks(.success(Self.values(developerMode: nil)), ddi: nil)["developer_mode"]?.status == .unknown)
    }

    @Test("Developer Mode off names the setting and the image line does not send the person to Xcode")
    func developerModeOffNamesTheSetting() throws {
        let checks = try Self.checks(
            .success(Self.values(developerMode: false)),
            ddi: .success(IOSDDIStatus(mounted: false, developerModeEnabled: false))
        )
        let mode = try #require(checks["developer_mode"]?.diagnostic)
        #expect(mode.code == "developer_mode_disabled")
        #expect(mode.message.contains("Settings › Privacy & Security › Developer Mode"))
        let image = try #require(checks["developer_disk_image"])
        #expect(image.status == .unknown)
        #expect(image.diagnostic?.code != "ddi_missing")
        #expect(image.diagnostic?.message.contains("Xcode") == false)
    }

    @Test("An unmounted developer disk image is ddi_missing and points at Xcode; a failed read is unknown")
    func ddi() throws {
        let missing = try Self.checks(.success(Self.values()), ddi: .success(IOSDDIStatus(mounted: false, developerModeEnabled: true)))
        #expect(missing["developer_disk_image"]?.status == .blocked)
        #expect(missing["developer_disk_image"]?.diagnostic?.code == "ddi_missing")
        #expect(missing["developer_disk_image"]?.diagnostic?.message.contains("Xcode") == true)
        let failed = try Self.checks(.success(Self.values()), ddi: .failure(IOSLockdownFailure.other("x")))
        #expect(failed["developer_disk_image"]?.status == .unknown)
    }

    @Test("Wi-Fi connections off is attention; a failed read is unknown")
    func wifi() throws {
        let off = try Self.checks(.success(Self.values()), wireless: .success(IOSWirelessState(connectionsEnabled: false)))
        #expect(off["wifi_connections"]?.status == .attention)
        let failed = try Self.checks(.success(Self.values()), wireless: .failure(IOSLockdownFailure.other("x")))
        #expect(failed["wifi_connections"]?.status == .unknown)
        #expect(try Self.checks(.success(Self.values()))["wifi_connections"] == nil)
    }

    @Test("Transport reports usb and network routes")
    func transport() throws {
        let check = try IOSDeviceReadinessChecks.transportCheck([.network])
        #expect(check.status == .passed)
        #expect(check.diagnostic?.fields.first { $0.key == "usb" }?.value == "false")
        #expect(check.diagnostic?.fields.first { $0.key == "network" }?.value == "true")
        #expect(try IOSDeviceReadinessChecks.transportCheck([]).status == .blocked)
    }

    @Test("The library check compares the linked ABI with the expected one")
    func library() throws {
        #expect(try IOSDeviceReadinessChecks.libraryCheck(IOSLibraryABI(linked: 14, expected: 14)).status == .passed)
        #expect(try IOSDeviceReadinessChecks.libraryCheck(IOSLibraryABI(linked: 13, expected: 14)).status == .blocked)
    }

    @Test("usbmuxd answering passes; failing or hanging is blocked; the library check follows")
    func host() async throws {
        let ok = IOSDeviceReadinessChecks(
            usbmuxdProbe: { 1 }, libraryABI: { IOSLibraryABI(linked: 14, expected: 14) }, lockdown: StubLockdown { _ in Self.values() }
        )
        #expect(try await ok.hostChecks().map(\.code) == ["usbmuxd", "idevice_library"])
        #expect(try await ok.hostChecks().allSatisfy { $0.status == .passed })

        let down = IOSDeviceReadinessChecks(usbmuxdProbe: { throw IOSLockdownFailure.other("gone") }, lockdown: StubLockdown { _ in Self.values() })
        #expect(try await down.hostChecks().first?.status == .blocked)

        let hung = IOSDeviceReadinessChecks(
            usbmuxdProbe: { try await Task.sleep(for: .seconds(30)); return 0 },
            lockdown: StubLockdown { _ in Self.values() },
            timeoutNanoseconds: 50_000_000
        )
        #expect(try await hung.hostChecks().first?.status == .blocked)
    }

    @Test("Two devices are read in parallel; a slow one times out without holding back the other")
    func twoDevices() async throws {
        let lockdown = StubLockdown { udid in
            if udid == Self.other.udid { try await Task.sleep(for: .seconds(30)) }
            return Self.values(name: "Fast iPhone")
        }
        let checks = IOSDeviceReadinessChecks(
            usbmuxdProbe: { 2 }, lockdown: lockdown,
            ddiStatus: StubDDI { _ in IOSDDIStatus(mounted: true, developerModeEnabled: true) },
            timeoutNanoseconds: 100_000_000
        )
        let start = ContinuousClock.now
        let result = try await checks.run(devices: [Self.phone, Self.other])
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(result.map(\.deviceID.nativeIdentifier) == [Self.phone.udid, Self.other.udid])
        #expect(result[0].name == "Fast iPhone")
        #expect(result[0].checks.first { $0.code == "pairing" }?.status == .passed)
        #expect(result[1].name == Self.other.udid)
        #expect(result[1].checks.first { $0.code == "pairing" }?.status == .unknown)
        #expect(result[1].checks.first { $0.code == "transport" }?.status == .passed)
    }
}

private struct StubLockdown: IOSLockdownReading {
    let read: @Sendable (String) async throws -> IOSLockdownValues
    init(_ read: @escaping @Sendable (String) async throws -> IOSLockdownValues) { self.read = read }
    func readValues(udid: String, transport: DeviceTransport) async throws -> IOSLockdownValues { try await read(udid) }
}

private struct StubDDI: IOSDDIStatusReading {
    let read: @Sendable (String) async throws -> IOSDDIStatus
    init(_ read: @escaping @Sendable (String) async throws -> IOSDDIStatus) { self.read = read }
    func readStatus(udid: String, transport: DeviceTransport) async throws -> IOSDDIStatus { try await read(udid) }
}
