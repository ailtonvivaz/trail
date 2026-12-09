import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

@Suite("Android AVD skin inspector")
struct AndroidAVDSkinInspectorTests {
    private static let unskinnedConfig = """
        avd.ini.encoding=UTF-8
        hw.device.name=pixel_8
        hw.lcd.width=1080
        # comment stays
        skin.dynamic=no
        target=android-36

        """

    @Test("No skin.path with local art: repairable, plan points at the SDK skin")
    func notDeclaredRepairable() async throws {
        let fixture = try Fixture(config: Self.unskinnedConfig, skins: ["pixel_8"])
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinNotDeclared)
        #expect(diagnosis.hardwareModel == "pixel_8")
        let plan = try #require(diagnosis.repair)
        #expect(plan.skinPath == fixture.skin("pixel_8").path)
        #expect(plan.lines == [
            "skin.dynamic=yes",
            "skin.name=pixel_8",
            "skin.path=\(fixture.skin("pixel_8").path)",
        ])
    }

    @Test("No skin.path and no local art: skinNotOnThisMac")
    func notDeclaredNotOnMac() async throws {
        let fixture = try Fixture(config: Self.unskinnedConfig, skins: [])
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinNotDeclared)
        #expect(diagnosis.repair == nil)
        #expect(diagnosis.unrepairableReason == .skinNotOnThisMac)
    }

    @Test("A skin.path without layout is skinPathMissing")
    func pathMissing() async throws {
        let fixture = try Fixture(
            config: "hw.device.name=pixel_8\nskin.path=pixel_6_pro\n",
            skins: ["pixel_8"]
        )
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinPathMissing)
        #expect(diagnosis.declaredSkinPath == "pixel_6_pro")
        #expect(diagnosis.repair != nil)
    }

    @Test("No hardware profile and unreadable config are unrepairable")
    func unrepairable() async throws {
        let noProfile = try Fixture(config: "target=android-36\n", skins: ["pixel_8"])
        let diagnosis = try noProfile.inspector.diagnose(noProfile.deviceID)
        #expect(diagnosis.state == .noHardwareProfile)
        #expect(diagnosis.unrepairableReason == .noHardwareProfile)

        let missing = try Fixture(config: nil, skins: ["pixel_8"])
        let unreadable = try missing.inspector.diagnose(missing.deviceID)
        #expect(unreadable.state == .configUnreadable)
        #expect(unreadable.unrepairableReason == .configUnreadable)
    }

    @Test("A foldable skin (closed/ + default/) counts as local art and as available")
    func foldable() async throws {
        let fixture = try Fixture(
            config: "hw.device.name=pixel_9_pro_fold\n",
            skins: [],
            foldableSkins: ["pixel_9_pro_fold"]
        )
        let before = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(before.repair?.skinPath == fixture.skin("pixel_9_pro_fold").path)
        let result = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        #expect(result.diagnosis.state == .available)
    }

    @Test("Confirmed repair writes the lines, keeps the rest and backs up the original")
    func confirmedRepair() async throws {
        let fixture = try Fixture(config: Self.unskinnedConfig, skins: ["pixel_8"])
        let result = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        #expect(result.applied)
        #expect(result.diagnosis.state == .available)

        let backup = try #require(result.backupPath)
        #expect(backup.hasSuffix("config.ini.trail-backup-20261121T120000Z"))
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == Self.unskinnedConfig)

        let written = try String(contentsOf: fixture.configURL, encoding: .utf8)
        let skinPath = fixture.skin("pixel_8").path
        #expect(written == """
            avd.ini.encoding=UTF-8
            hw.device.name=pixel_8
            hw.lcd.width=1080
            # comment stays
            skin.dynamic=yes
            target=android-36
            skin.name=pixel_8
            skin.path=\(skinPath)

            """)
    }

    @Test("Unconfirmed repair and repair of an available skin write nothing")
    func noWrite() async throws {
        let fixture = try Fixture(config: Self.unskinnedConfig, skins: ["pixel_8"])
        let plan = try await fixture.inspector.repair(fixture.deviceID, confirmed: false)
        #expect(!plan.applied && plan.backupPath == nil && plan.diagnosis.repair != nil)
        #expect(try String(contentsOf: fixture.configURL, encoding: .utf8) == Self.unskinnedConfig)

        _ = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        let again = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        #expect(!again.applied && again.backupPath == nil)
        let backups = try FileManager.default.contentsOfDirectory(atPath: fixture.avdRoot.path)
            .filter { $0.hasPrefix("config.ini.trail-backup-") }
        #expect(backups.count == 1)
    }

    @Test("Unsafe AVD names are rejected")
    func unsafeName() async throws {
        let fixture = try Fixture(config: Self.unskinnedConfig, skins: ["pixel_8"])
        let unsafe = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "../escape")
        #expect(throws: TrailError.self) { try fixture.inspector.diagnose(unsafe) }
        await #expect(throws: TrailError.self) { try await fixture.inspector.repair(unsafe, confirmed: true) }
    }

    @Test("A frame turned off on purpose (_no_skin, a bare resolution) is a choice, never repaired")
    func frameDisabled() async throws {
        for declared in ["_no_skin", "1080x2400"] {
            let fixture = try Fixture(config: "hw.device.name=pixel_8\nskin.path=\(declared)\n", skins: ["pixel_8"])
            let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
            #expect(diagnosis.state == .frameDisabled)
            #expect(!diagnosis.needsAttention && diagnosis.repair == nil)
            let result = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
            #expect(!result.applied)
        }
    }

    @Test("A declared foldable skin with only one posture folder is available, as the resolver reads it")
    func partialFoldable() async throws {
        let fixture = try Fixture(config: "hw.device.name=pixel_9_pro_fold\n", skins: [])
        let dir = fixture.skin("pixel_9_pro_fold").appendingPathComponent("default", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("parts {}".utf8).write(to: dir.appendingPathComponent("layout"))
        try Data("hw.device.name=pixel_9_pro_fold\nskin.path=\(fixture.skin("pixel_9_pro_fold").path)\n".utf8)
            .write(to: fixture.configURL)
        #expect(try fixture.inspector.diagnose(fixture.deviceID).state == .available)
    }

    @Test("An AVD whose <name>.ini points elsewhere (avdmanager -p) is read and repaired there")
    func avdOutsideDirectory() async throws {
        let fixture = try Fixture(config: nil, skins: ["pixel_8"])
        let elsewhere = fixture.root.appendingPathComponent("ext/Trail_Pixel.avd", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let config = elsewhere.appendingPathComponent("config.ini")
        try Data("hw.device.name=pixel_8\n".utf8).write(to: config)
        try Data("path=\(elsewhere.path)\n".utf8)
            .write(to: fixture.avdRoot.deletingLastPathComponent().appendingPathComponent("Trail_Pixel.ini"))
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinNotDeclared)
        #expect(diagnosis.repair?.configPath == config.standardizedFileURL.path)
        #expect(try await fixture.inspector.repair(fixture.deviceID, confirmed: true).applied)
    }

    @Test("A stale absolute path= (an .ini restored from another Mac) falls back to <name>.avd")
    func staleDeclaredPath() async throws {
        let fixture = try Fixture(config: "hw.device.name=pixel_8\n", skins: ["pixel_8"])
        try Data("path=/Users/someone-else/.android/avd/Trail_Pixel.avd\n".utf8)
            .write(to: fixture.avdRoot.deletingLastPathComponent().appendingPathComponent("Trail_Pixel.ini"))
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinNotDeclared)
        #expect(diagnosis.repair?.configPath == fixture.configURL.standardizedFileURL.path)
    }

    @Test("A symlinked config.ini stays a symlink; its target gets the lines")
    func symlinkedConfig() async throws {
        let fixture = try Fixture(config: nil, skins: ["pixel_8"])
        let target = fixture.root.appendingPathComponent("dotfiles-config.ini")
        try Data(Self.unskinnedConfig.utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: fixture.configURL, withDestinationURL: target)
        #expect(try await fixture.inspector.repair(fixture.deviceID, confirmed: true).applied)
        let kind = try FileManager.default.attributesOfItem(atPath: fixture.configURL.path)[.type] as? FileAttributeType
        #expect(kind == .typeSymbolicLink)
        #expect(try String(contentsOf: target, encoding: .utf8).contains("skin.name=pixel_8"))
    }

    @Test("Rewrite keeps CRLF line endings")
    func rewriteCRLF() {
        #expect(AndroidAVDSkinInspector.rewrite("a=1\r\nskin.name=x\r\n", with: ["skin.name=p", "skin.dynamic=yes"])
            == "a=1\r\nskin.name=p\r\nskin.dynamic=yes\r\n")
    }

    @Test("Rewrite with mixed line endings replaces in place, each line keeping its own ending")
    func rewriteMixedEndings() {
        #expect(AndroidAVDSkinInspector.rewrite("a=1\nskin.path=old\r\nb=2\r\n", with: ["skin.path=/s/p", "skin.name=p"])
            == "a=1\nskin.path=/s/p\r\nb=2\r\nskin.name=p\r\n")
    }

    @Test("Rewrite replaces in place, drops repeats and appends the absent keys")
    func rewrite() {
        let lines = ["skin.dynamic=yes", "skin.name=p", "skin.path=/s/p"]
        #expect(AndroidAVDSkinInspector.rewrite("a=1\nskin.name=x\nskin.name=y\nb=2", with: lines)
            == "a=1\nskin.name=p\nb=2\nskin.dynamic=yes\nskin.path=/s/p\n")
        #expect(AndroidAVDSkinInspector.rewrite("", with: lines)
            == "skin.dynamic=yes\nskin.name=p\nskin.path=/s/p\n")
    }
}

extension AndroidAVDSkinInspectorTests {
    @Test("No local art but Android Studio's art is pinned: repairable from AOSP, copied before the lines")
    func downloadableArt() async throws {
        let layout = Data("parts {}".utf8)
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_8": [.init(
                path: "layout",
                byteCount: layout.count,
                sha256: AndroidRunnerArtifactDigest.hexDigest(of: layout)
            )]]
        )
        let fixture = try Fixture(
            config: Self.unskinnedConfig,
            skins: [],
            art: (manifest, StaticArtFetcher(files: ["layout": layout]))
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        let plan = try #require(diagnosis.repair)
        #expect(diagnosis.trailShowsFrame)
        #expect(plan.skinPath == fixture.skin("pixel_8").path)
        #expect(plan.artSource?.contains("/abc123/artwork/resources/device-art-resources/pixel_8/") == true)

        let result = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        #expect(result.applied)
        #expect(result.diagnosis.state == .available)
        #expect(try Data(contentsOf: fixture.skin("pixel_8").appendingPathComponent("layout")) == layout)
    }

    @Test("A download that fails writes nothing: no art copied, config.ini untouched")
    func failedDownloadWritesNothing() async throws {
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_8": [.init(path: "layout", byteCount: 3, sha256: String(repeating: "0", count: 64))]]
        )
        let fixture = try Fixture(
            config: Self.unskinnedConfig,
            skins: [],
            art: (manifest, StaticArtFetcher(files: ["layout": Data("bad".utf8)]))
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let original = try Data(contentsOf: fixture.configURL)

        await #expect(throws: TrailError.self) {
            try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        }
        #expect(try Data(contentsOf: fixture.configURL) == original)
        #expect(!FileManager.default.fileExists(atPath: fixture.skin("pixel_8").path))
    }

    @Test("Art without a layout is never offered: nothing Trail could draw")
    func layoutlessArtIsNotOffered() throws {
        let back = Data("back".utf8)
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_8": [.init(
                path: "back.webp",
                byteCount: back.count,
                sha256: AndroidRunnerArtifactDigest.hexDigest(of: back)
            )]]
        )
        let fixture = try Fixture(
            config: Self.unskinnedConfig,
            skins: [],
            art: (manifest, StaticArtFetcher(files: ["back.webp": back]))
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.repair == nil)
        #expect(diagnosis.unrepairableReason == .skinNotOnThisMac)
    }

    @Test("A skin folder left without a layout is replaced by the downloaded art")
    func staleSkinFolderIsReplaced() async throws {
        let layout = Data("parts {}".utf8)
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_8": [.init(
                path: "layout",
                byteCount: layout.count,
                sha256: AndroidRunnerArtifactDigest.hexDigest(of: layout)
            )]]
        )
        let fixture = try Fixture(
            config: Self.unskinnedConfig,
            skins: [],
            art: (manifest, StaticArtFetcher(files: ["layout": layout]))
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.createDirectory(at: fixture.skin("pixel_8"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: fixture.skin("pixel_8").appendingPathComponent("port_back.webp"))

        let result = try await fixture.inspector.repair(fixture.deviceID, confirmed: true)
        #expect(result.applied)
        #expect(try Data(contentsOf: fixture.skin("pixel_8").appendingPathComponent("layout")) == layout)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.skin("pixel_8").deletingLastPathComponent().path)
        #expect(leftovers == ["pixel_8"])
    }

    @Test("Without an SDK folder on this Mac the download repair is not offered")
    func noSDKNoDownloadRepair() throws {
        let layout = Data("parts {}".utf8)
        let manifest = AndroidDeviceArtManifest(
            commit: "abc123",
            devices: ["pixel_8": [.init(
                path: "layout",
                byteCount: layout.count,
                sha256: AndroidRunnerArtifactDigest.hexDigest(of: layout)
            )]]
        )
        let fixture = try Fixture(
            config: Self.unskinnedConfig,
            skins: [],
            art: (manifest, StaticArtFetcher(files: ["layout": layout]))
        )
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("sdk"))

        #expect(try fixture.inspector.diagnose(fixture.deviceID).repair == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("sdk").path))
    }

    @Test("A legacy profile id (Nexus 5) finds its skin folder (nexus_5)")
    func legacyProfileID() throws {
        let fixture = try Fixture(config: "hw.device.name=Nexus 5\n", skins: ["nexus_5"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let plan = try #require(try fixture.inspector.diagnose(fixture.deviceID).repair)
        #expect(plan.skinPath == fixture.skin("nexus_5").path)
        #expect(plan.lines.contains("skin.name=nexus_5"))
    }

    @Test("A declared skin that is gone stays skinPathMissing even without a hardware profile")
    func missingSkinWithoutProfile() throws {
        let fixture = try Fixture(config: "skin.path=/gone/skins/pixel_6\n", skins: [])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let diagnosis = try fixture.inspector.diagnose(fixture.deviceID)
        #expect(diagnosis.state == .skinPathMissing)
        #expect(diagnosis.unrepairableReason == .noHardwareProfile)
    }
}

private struct Fixture {
    let root: URL
    let avdRoot: URL
    let configURL: URL
    let deviceID: DeviceID
    let inspector: AndroidAVDSkinInspector

    init(
        config: String?,
        skins: [String],
        foldableSkins: [String] = [],
        art: (manifest: AndroidDeviceArtManifest, fetcher: any AndroidDeviceArtFetching)? = nil
    ) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("avd-skin-inspector-\(UUID().uuidString)", isDirectory: true)
        let avdDirectory = root.appendingPathComponent("avd", isDirectory: true)
        let sdk = root.appendingPathComponent("sdk", isDirectory: true)
        avdRoot = avdDirectory.appendingPathComponent("Trail_Pixel.avd", isDirectory: true)
        configURL = avdRoot.appendingPathComponent("config.ini")
        let files = FileManager.default
        try files.createDirectory(at: avdRoot, withIntermediateDirectories: true)
        try files.createDirectory(at: sdk, withIntermediateDirectories: true)
        if let config { try Data(config.utf8).write(to: configURL) }
        for name in skins {
            let dir = sdk.appendingPathComponent("skins/\(name)", isDirectory: true)
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("parts {}".utf8).write(to: dir.appendingPathComponent("layout"))
        }
        for name in foldableSkins {
            for posture in ["closed", "default"] {
                let dir = sdk.appendingPathComponent("skins/\(name)/\(posture)", isDirectory: true)
                try files.createDirectory(at: dir, withIntermediateDirectories: true)
                try Data("parts {}".utf8).write(to: dir.appendingPathComponent("layout"))
            }
        }
        deviceID = try DeviceID(namespace: .androidEmulator, nativeIdentifier: "Trail_Pixel")
        let dataDirectory = root.appendingPathComponent("data", isDirectory: true)
        inspector = AndroidAVDSkinInspector(
            avdDirectory: avdDirectory,
            sdkRoots: [sdk],
            artStore: art.map {
                AndroidDeviceArtStore(
                    dataDirectory: dataDirectory,
                    manifest: $0.manifest,
                    fetcher: $0.fetcher
                )
            },
            now: { Date(timeIntervalSince1970: 1_795_262_400) } // 2026-11-21T12:00:00Z
        )
    }

    func skin(_ name: String) -> URL {
        root.appendingPathComponent("sdk/skins/\(name)", isDirectory: true).standardizedFileURL
    }
}
