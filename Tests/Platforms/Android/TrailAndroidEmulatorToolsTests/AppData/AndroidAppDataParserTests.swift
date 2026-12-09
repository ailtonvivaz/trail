import Foundation
import Testing
@testable import TrailAndroidToolsShared
import TrailRuntime
import TrailTools

@Suite("Android App Data parsers")
struct AndroidAppDataParserTests {
    @Test("Source tokens reject traversal and shell metacharacters", arguments: [
        "../etc/passwd",
        "/etc/passwd",
        "databases/../x",
        "a//b",
        "",
        "databases/x;rm",
    ])
    func rejectsUnsafeSourceTokens(_ sourceID: String) {
        #expect(throws: TrailError.self) {
            try AndroidAppDataSourceToken.validate(sourceID)
        }
    }

    @Test("Provider source references reject undiscovered sidecars and nested paths", arguments: [
        "databases/app.db-wal",
        "databases/app.db-shm",
        "databases/app.db-journal",
        "databases/nested/app.db",
        "files/mmkv/.hidden",
        "files/mmkv/store.crc",
        "files/mmkv/nested/store",
    ])
    func rejectsNonProviderSourceReferences(_ sourceID: String) {
        #expect(throws: TrailError.self) {
            try AndroidAppDataSourceReference.parse(sourceID)
        }
    }

    @Test("SharedPreferences XML decodes scalar types and entities")
    func parsesSharedPreferences() throws {
        let data = Data("""
        <?xml version='1.0' encoding='utf-8' standalone='yes' ?>
        <map>
          <string name="name">Ana &amp; Bia</string>
          <boolean name="active" value="true" />
          <int name="age" value="30" />
        </map>
        """.utf8)

        let result = try AndroidSharedPreferencesParser.parse(data)

        #expect(result.entries.map { "\($0.key):\($0.type ?? "")=\($0.value)" } == [
            "active:boolean=true",
            "age:int=30",
            "name:string=Ana & Bia",
        ])
        #expect(result.truncated == false)
    }

    @Test("SharedPreferences values are truncated at the UTF-8 cell bound")
    func boundsSharedPreferencesValues() throws {
        let value = String(repeating: "🙂", count: AppDataLimits.maximumCellBytes)
        let data = Data("<map><string name=\"large\">\(value)</string></map>".utf8)

        let result = try AndroidSharedPreferencesParser.parse(data)
        let entry = try #require(result.entries.first)

        #expect(entry.truncated)
        #expect(entry.value.hasSuffix("…"))
        #expect(entry.value.utf8.count <= AppDataLimits.maximumCellBytes)
        #expect(result.truncated)
    }

    @Test("SharedPreferences rejects DTD entities before XML expansion")
    func rejectsSharedPreferencesEntities() {
        let data = Data("""
        <!DOCTYPE map [<!ENTITY repeated "secret">]>
        <map><string name="value">&repeated;</string></map>
        """.utf8)

        #expect(throws: AndroidAppDataParsingError.self) {
            try AndroidSharedPreferencesParser.parse(data)
        }
    }

    @Test("MMKV keeps the latest value, applies tombstones, and renders binary values")
    func parsesMMKVAppendLog() throws {
        let body = Data.concatenating([
            mmkvEntry("name", protobufString("ana")),
            mmkvEntry("count", varint(42)),
            mmkvEntry("flag", Data([1])),
            mmkvEntry("blob", Data([0xFF, 0xFE, 0xFD, 0, 1, 2, 3, 4, 5, 6, 7, 8])),
            mmkvEntry("gone", protobufString("temporary")),
            mmkvEntry("name", protobufString("bia")),
            mmkvEntry("gone", Data()),
        ])
        var header = UInt32(body.count).littleEndian
        let data = withUnsafeBytes(of: &header) { Data($0) } + body

        let parsed = try AndroidAppDataMMKVReader.parse(data)
        let entries = parsed.entries
        let byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.key, $0) })

        #expect(byKey["name"]?.value == "bia")
        #expect(byKey["name"]?.type == "string")
        #expect(byKey["count"]?.value == "42")
        #expect(byKey["count"]?.type == "int")
        #expect(byKey["flag"]?.value == "true")
        #expect(byKey["blob"]?.type == "bytes")
        #expect(byKey["blob"]?.value.hasPrefix("0x") == true)
        #expect(byKey["gone"] == nil)
        #expect(entries.count == 4)
    }

    @Test("MMKV accepts the extended header observed in current libraries")
    func parsesExtendedMMKVHeader() throws {
        let body = mmkvEntry("name", protobufString("trail"))
        var size = UInt32(body.count + 4).littleEndian
        var sequence = UInt32(0xE7E7_C71B).littleEndian
        let data = withUnsafeBytes(of: &size) { Data($0) }
            + withUnsafeBytes(of: &sequence) { Data($0) }
            + body

        let entries = try AndroidAppDataMMKVReader.parse(data).entries

        #expect(entries.map(\.key) == ["name"])
        #expect(entries.first?.value == "trail")
    }

    @Test("MMKV returns a bounded partial result instead of misreporting a large map as corrupt")
    func boundsMMKVEntries() throws {
        var body = Data()
        for index in 0 ... AppDataLimits.maximumEntriesPerGroup {
            body.append(mmkvEntry("key-\(index)", varint(index + 2)))
        }
        var size = UInt32(body.count).littleEndian
        let data = withUnsafeBytes(of: &size) { Data($0) } + body

        let parsed = try AndroidAppDataMMKVReader.parse(data)

        #expect(parsed.entries.count == AppDataLimits.maximumEntriesPerGroup)
        #expect(parsed.truncated)
    }

    @Test("MMKV bounds a large value before returning it")
    func boundsLargeMMKVValue() throws {
        let value = String(repeating: "🙂", count: AppDataLimits.maximumCellBytes)
        let body = mmkvEntry("large", protobufString(value))
        var size = UInt32(body.count).littleEndian
        let data = withUnsafeBytes(of: &size) { Data($0) } + body

        let parsed = try AndroidAppDataMMKVReader.parse(data)
        let entry = try #require(parsed.entries.first)

        #expect(entry.truncated)
        #expect(entry.value.hasSuffix("…"))
        #expect(entry.value.utf8.count <= AppDataLimits.maximumCellBytes)
        #expect(parsed.truncated)
    }
}

private func varint(_ number: Int) -> Data {
    var value = number
    var bytes: [UInt8] = []
    repeat {
        let byte = UInt8(value & 0x7F)
        value >>= 7
        bytes.append(value > 0 ? byte | 0x80 : byte)
    } while value > 0
    return Data(bytes)
}

private func mmkvEntry(_ key: String, _ value: Data) -> Data {
    let keyData = Data(key.utf8)
    return varint(keyData.count) + keyData + varint(value.count) + value
}

private func protobufString(_ value: String) -> Data {
    let data = Data(value.utf8)
    return varint(data.count) + data
}

private extension Data {
    static func concatenating(_ values: [Data]) -> Data {
        values.reduce(into: Data()) { $0.append($1) }
    }
}
