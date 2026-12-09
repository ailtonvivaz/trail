import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android application details parser")
struct AndroidApplicationDetailsParserTests {
    @Test("Reads dates, minimum SDK and the debuggable flag from the first package block")
    func readsPackageDetails() throws {
        let dump = """
        Packages:
          Package [com.trail.sample] (8d2f1a0):
            userId=10190
            versionCode=12 minSdk=24 targetSdk=35
            versionName=1.4.0
            codePath=/data/app/~~abc==/com.trail.sample-xyz==
            pkgFlags=[ DEBUGGABLE HAS_CODE ALLOW_CLEAR_USER_DATA ALLOW_BACKUP ]
            firstInstallTime=2026-11-07 13:22:01
            lastUpdateTime=2026-11-18 09:05:44
        Hidden system packages:
          Package [com.trail.sample] (1111):
            versionCode=1 minSdk=21 targetSdk=30
            firstInstallTime=2020-01-01 00:00:00
        """
        let utc = try #require(TimeZone(identifier: "UTC"))
        let details = AndroidApplicationParser.packageDetails(from: dump, timeZone: utc)
        #expect(details.minSdk == "24")
        #expect(details.targetSdk == "35")
        #expect(details.debuggable == true)
        let formatter = ISO8601DateFormatter()
        #expect(details.firstInstallTime == formatter.date(from: "2026-11-07T13:22:01Z"))
        #expect(details.lastUpdateTime == formatter.date(from: "2026-11-18T09:05:44Z"))
    }

    @Test("A release build is not debuggable")
    func releaseIsNotDebuggable() {
        let details = AndroidApplicationParser.packageDetails(
            from: "  Package [com.example] (1):\n    pkgFlags=[ HAS_CODE ALLOW_CLEAR_USER_DATA ]"
        )
        #expect(details.debuggable == false)
    }

    @Test("Lists the base APK first, then the splits")
    func ordersAPKPaths() {
        let paths = AndroidApplicationParser.apkPaths(from: """
        package:/data/app/~~a==/p-b==/split_config.arm64_v8a.apk
        package:/data/app/~~a==/p-b==/base.apk
        package:/data/app/~~a==/p-b==/split_config.xxhdpi.apk
        """)
        #expect(paths.first == "/data/app/~~a==/p-b==/base.apk")
        #expect(paths.count == 3)
    }

    @Test("Reads version, build and system flag from the package block")
    func readsIdentity() {
        let details = AndroidApplicationParser.packageDetails(from: """
        Packages:
          Package [com.android.chrome] (1):
            versionCode=6099 minSdk=29 targetSdk=35
            versionName=130.0 beta
            pkgFlags=[ SYSTEM HAS_CODE ALLOW_CLEAR_USER_DATA ]
        """)
        #expect(details.versionName == "130.0 beta")
        #expect(details.versionCode == "6099")
        #expect(details.isSystem)
        #expect(details.debuggable == false)
    }

    @Test("Declared links: browsable custom schemes, and hosts of browsable web filters")
    func readsDeclaredLinks() {
        // The shape of `dumpsys package` for a production app on API 36 (trimmed).
        let dump = """
        Activity Resolver Table:
          Schemes:
              exampleapp:
                2520fac br.com.example/.MainActivity filter 5878c7b
                  Action: "android.intent.action.VIEW"
                  Category: "android.intent.category.DEFAULT"
                  Category: "android.intent.category.BROWSABLE"
                  Scheme: "exampleapp"
              https:
                2520fac br.com.example/.MainActivity filter 8bf4475
                  Action: "android.intent.action.VIEW"
                  Category: "android.intent.category.BROWSABLE"
                  Scheme: "https"
                  Authority: "links.example.com": -1
                  AutoVerify=true
              internal:
                1 br.com.example/.Hidden filter 1
                  Action: "android.intent.action.VIEW"
                  Scheme: "internal"

          Non-Data Actions:
              android.intent.action.MAIN:
                2520fac br.com.example/.MainActivity filter 7c9fc0a
                  Action: "android.intent.action.MAIN"

        Receiver Resolver Table:
          Schemes:
              receiver:
                1 br.com.example/.Receiver filter 2
                  Category: "android.intent.category.BROWSABLE"
                  Scheme: "receiver"
        """
        let links = AndroidApplicationParser.declaredLinks(from: dump)
        #expect(links.schemes == ["exampleapp"])
        #expect(links.domains == ["links.example.com"])
    }

    @Test("A compiled manifest tells a profileable build; malformed bytes answer nil")
    func readsProfileable() {
        #expect(AndroidBinaryManifest.isProfileableByShell(AXMLFixture.manifest(profileable: true)) == true)
        #expect(AndroidBinaryManifest.isProfileableByShell(AXMLFixture.manifest(profileable: false)) == false)
        #expect(AndroidBinaryManifest.isProfileableByShell(AXMLFixture.manifest(profileable: true, enabled: false)) == false)
        #expect(AndroidBinaryManifest.isProfileableByShell(Data()) == nil)
        #expect(AndroidBinaryManifest.isProfileableByShell(Data([0x03, 0x00, 0x08, 0x00, 0xFF, 0xFF, 0xFF, 0x7F])) == nil)
        var truncated = AXMLFixture.manifest(profileable: true)
        truncated.removeLast(10)
        #expect(AndroidBinaryManifest.isProfileableByShell(truncated) == nil)
        // Two string pools: malformed.
        var twoPools = AXMLFixture.manifest(profileable: true)
        let pool = twoPools.subdata(in: 8..<(8 + Int(twoPools[12]) + Int(twoPools[13]) << 8))
        twoPools.insert(contentsOf: pool, at: 8 + pool.count)
        twoPools.replaceSubrange(4..<8, with: withUnsafeBytes(of: UInt32(twoPools.count).littleEndian) { Data($0) })
        #expect(AndroidBinaryManifest.isProfileableByShell(twoPools) == nil)
    }

    @Test("The manifest's compileSdkVersion is read as an integer attribute")
    func readsCompileSdk() {
        let facts = AndroidBinaryManifest.facts(AXMLFixture.manifest(profileable: false, compileSdk: 35))
        #expect(facts == .init(profileableByShell: false, compileSdkVersion: 35))
        #expect(AndroidBinaryManifest.facts(AXMLFixture.manifest(profileable: true))?.compileSdkVersion == nil)
    }
}

/// A minimal Android binary XML: string pool (UTF-16) + `<manifest>` + optional `<profileable>`.
private enum AXMLFixture {
    static func manifest(profileable: Bool, enabled: Bool = true, compileSdk: UInt32? = nil) -> Data {
        let strings = ["manifest", "profileable", "shell", "enabled", "compileSdkVersion"]
        var pool = Data()
        var offsets = Data()
        for string in strings {
            offsets.append(u32(UInt32(pool.count)))
            pool.append(u16(UInt16(string.utf16.count)))
            for unit in string.utf16 { pool.append(u16(unit)) }
            pool.append(u16(0))
        }
        while pool.count % 4 != 0 { pool.append(0) }
        let poolHeader = 28
        var stringChunk = Data()
        stringChunk.append(u16(0x0001)); stringChunk.append(u16(UInt16(poolHeader)))
        stringChunk.append(u32(UInt32(poolHeader + offsets.count + pool.count)))
        stringChunk.append(u32(UInt32(strings.count))); stringChunk.append(u32(0)); stringChunk.append(u32(0))
        stringChunk.append(u32(UInt32(poolHeader + offsets.count))); stringChunk.append(u32(0))
        stringChunk.append(offsets); stringChunk.append(pool)

        var body = Data()
        body.append(element(name: 0, attributes: compileSdk.map { [(4, 0x10, $0)] } ?? []))
        if profileable {
            body.append(element(name: 1, attributes: [(2, 0x12, UInt32.max), (3, 0x12, enabled ? .max : 0)]))
        }
        var file = Data()
        file.append(u16(0x0003)); file.append(u16(8))
        file.append(u32(UInt32(8 + stringChunk.count + body.count)))
        file.append(stringChunk); file.append(body)
        return file
    }

    private static func element(name: UInt32, attributes: [(UInt32, UInt8, UInt32)]) -> Data {
        var chunk = Data()
        chunk.append(u16(0x0102)); chunk.append(u16(16))
        chunk.append(u32(UInt32(16 + 20 + attributes.count * 20)))
        chunk.append(u32(1)); chunk.append(u32(.max))
        chunk.append(u32(.max)); chunk.append(u32(name))
        chunk.append(u16(20)); chunk.append(u16(20)); chunk.append(u16(UInt16(attributes.count)))
        chunk.append(u16(0)); chunk.append(u16(0)); chunk.append(u16(0))
        for (attributeName, type, value) in attributes {
            chunk.append(u32(.max)); chunk.append(u32(attributeName)); chunk.append(u32(.max))
            chunk.append(u16(8)); chunk.append(0); chunk.append(type)
            chunk.append(u32(value))
        }
        return chunk
    }

    private static func u16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    private static func u32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
}
