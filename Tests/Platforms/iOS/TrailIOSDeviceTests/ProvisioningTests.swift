import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSDevice

private let udid = "00008140-001A2B3C4D5E801C"
private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func profilePlist(
    expiresIn: TimeInterval,
    devices: [String]? = [udid],
    allDevices: Bool = false,
    getTaskAllow: Bool = true
) -> Data {
    var root: [String: Any] = [
        "Name": "iOS Team Provisioning Profile: com.example.app",
        "UUID": "11111111-2222-3333-4444-555555555555",
        "TeamIdentifier": ["ABCDE12345"],
        "CreationDate": now.addingTimeInterval(-86400),
        "ExpirationDate": now.addingTimeInterval(expiresIn),
        "Entitlements": ["application-identifier": "ABCDE12345.com.example.app", "get-task-allow": getTaskAllow],
    ]
    if let devices { root["ProvisionedDevices"] = devices }
    if allDevices { root["ProvisionsAllDevices"] = true }
    return try! PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
}

/// A minimal arm64 Mach-O header with one LC_BUILD_VERSION.
private func machO(platform: UInt32) -> Data {
    func le(_ value: UInt32) -> [UInt8] { (0 ..< 4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    var bytes: [UInt8] = []
    bytes += le(0xFEED_FACF) + le(0x0100_000C) + le(0) + le(2) // magic, cputype, subtype, filetype
    bytes += le(1) + le(24) + le(0) + le(0) // ncmds, sizeofcmds, flags, reserved
    bytes += le(0x32) + le(24) + le(platform) + le(0) + le(0) + le(0)
    return Data(bytes)
}

@Suite("Provisioning profile and pre-install check (T1-a3, T1-d)")
struct ProvisioningTests {
    @Test("A bare plist decodes into the fields Trail uses")
    func decodesPlist() throws {
        let profile = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: 86400 * 5))
        #expect(profile.uuid == "11111111-2222-3333-4444-555555555555")
        #expect(profile.teamIdentifier == "ABCDE12345")
        #expect(profile.getTaskAllow)
        #expect(profile.distribution == .development)
        #expect(profile.covers(udid: udid.lowercased()))
        #expect(profile.covers(udid: "00008140001A2B3C4D5E801C"))
        #expect(!profile.covers(udid: "00008140-FFFFFFFFFFFFFFFF"))
    }

    @Test("Garbage is not a profile")
    func rejectsGarbage() {
        #expect(throws: ProvisioningProfileDecodingError.self) {
            try ProvisioningProfileDecoder.decode(Data("not a profile".utf8))
        }
    }

    @Test("Distribution follows the device list and get-task-allow")
    func distribution() throws {
        let adHoc = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: 1000, getTaskAllow: false))
        #expect(adHoc.distribution == .adHoc)
        let enterprise = try ProvisioningProfileDecoder.decode(
            profilePlist(expiresIn: 1000, devices: nil, allDevices: true, getTaskAllow: false)
        )
        #expect(enterprise.distribution == .enterprise)
        #expect(enterprise.covers(udid: "anything"))
        let store = try ProvisioningProfileDecoder.decode(
            profilePlist(expiresIn: 1000, devices: nil, getTaskAllow: false)
        )
        #expect(store.distribution == .store)
    }

    @Test("A UDID outside the profile is refused before upload")
    func udidOutside() {
        let artifact = ProvisioningArtifact(profileData: profilePlist(expiresIn: 86400 * 5, devices: ["OTHER"]))
        let result = ProvisioningPrecheck().evaluate(artifact, deviceUDID: udid, at: now)
        #expect(result.diagnostic?.code == "signature_invalid_for_udid")
        guard case .refused = result else { Issue.record("expected refusal"); return }
    }

    @Test("An App Store profile is refused before upload: no device installs it outside the store")
    func storeBuild() {
        let artifact = ProvisioningArtifact(profileData: profilePlist(expiresIn: 86400 * 60, devices: nil, getTaskAllow: false))
        let result = ProvisioningPrecheck().evaluate(artifact, deviceUDID: udid, at: now)
        #expect(result.diagnostic?.code == "store_build")
        guard case .refused = result else { Issue.record("expected refusal"); return }
    }

    @Test("An expired profile is refused")
    func expired() {
        let artifact = ProvisioningArtifact(profileData: profilePlist(expiresIn: -60))
        let result = ProvisioningPrecheck().evaluate(artifact, deviceUDID: udid, at: now)
        #expect(result.diagnostic?.code == "profile_expired")
        guard case .refused = result else { Issue.record("expected refusal"); return }
    }

    @Test("A profile close to the end is allowed with a warning and the days left")
    func expiring() {
        let artifact = ProvisioningArtifact(profileData: profilePlist(expiresIn: 86400 + 100))
        let result = ProvisioningPrecheck().evaluate(artifact, deviceUDID: udid, at: now)
        guard case let .allowed(profile, warning) = result else { Issue.record("expected allowed"); return }
        #expect(profile != nil)
        #expect(warning?.code == "profile_expiring")
        #expect(warning?.fields.contains(DiagnosticField(key: "daysRemaining", value: "1")) == true)
    }

    @Test("A healthy profile passes silently; no profile defers to the device")
    func healthy() {
        let ok = ProvisioningPrecheck().evaluate(
            ProvisioningArtifact(profileData: profilePlist(expiresIn: 86400 * 6)), deviceUDID: udid, at: now
        )
        #expect(ok.diagnostic == nil)
        let none = ProvisioningPrecheck().evaluate(ProvisioningArtifact(profileData: nil), deviceUDID: udid, at: now)
        guard case .allowed(nil, nil) = none else { Issue.record("expected allowed without profile"); return }
    }

    @Test("A simulator build is refused, by Mach-O header and by Info.plist")
    func simulator() {
        let byHeader = ProvisioningPrecheck().evaluate(
            ProvisioningArtifact(profileData: nil, executableHeader: machO(platform: 7)), deviceUDID: udid, at: now
        )
        #expect(byHeader.diagnostic?.code == "simulator_build")
        let device = ProvisioningPrecheck().evaluate(
            ProvisioningArtifact(profileData: nil, executableHeader: machO(platform: 2)), deviceUDID: udid, at: now
        )
        #expect(device.diagnostic == nil)
        let byPlist = ProvisioningPrecheck().evaluate(
            ProvisioningArtifact(profileData: nil, supportedPlatforms: ["iPhoneSimulator"]), deviceUDID: udid, at: now
        )
        #expect(byPlist.diagnostic?.code == "simulator_build")
    }

    @Test("Device diagnostic ignores other devices' profiles and long-valid ones")
    func deviceDiagnostic() throws {
        let expiring = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: 3600))
        let other = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: 3600, devices: ["OTHER"]))
        let valid = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: 86400 * 30))
        let policy = ProfileExpiryPolicy.default
        #expect(policy.deviceDiagnostic(profiles: [expiring], udid: udid, at: now)?.code == "profile_expiring")
        #expect(policy.deviceDiagnostic(profiles: [expiring, valid], udid: udid, at: now) == nil)
        #expect(policy.deviceDiagnostic(profiles: [other], udid: udid, at: now) == nil)
        let expired = try ProvisioningProfileDecoder.decode(profilePlist(expiresIn: -10))
        #expect(policy.deviceDiagnostic(profiles: [expired], udid: udid, at: now)?.code == "profile_expired")
    }

    @Test("Device errors map to actionable diagnostics by context")
    func failureTable() {
        let actionError = IOSDeviceServiceFailure.refused("CoreDevice.ActionError 3: operation not permitted")
        #expect(IOSDeviceFailureMapper.diagnostic(for: actionError, context: .appAccess)?.code == "requires_dev_signed_app")
        #expect(IOSDeviceFailureMapper.diagnostic(for: actionError, context: .other) == nil)

        let installd = IOSDeviceServiceFailure.refused(
            "installd: ApplicationVerificationFailed: A valid provisioning profile for this executable was not found (0xe8008015)"
        )
        #expect(IOSDeviceFailureMapper.diagnostic(for: installd, context: .install)?.code == "signature_invalid_for_udid")

        let expired = IOSDeviceServiceFailure.refused("The provisioning profile has expired")
        #expect(IOSDeviceFailureMapper.diagnostic(for: expired, context: .install)?.code == "profile_expired")

        #expect(IOSDeviceFailureMapper.diagnostic(for: .timeout("installd"), context: .install) == nil)
        #expect(IOSDeviceFailureMapper.diagnostic(for: .refused("disk full"), context: .install) == nil)
    }
}
