import Foundation
#if canImport(FoundationXML)
    import FoundationXML
#endif
import TrailRuntime
import TrailTools

enum AndroidAppDataSourceToken {
    static func validate(_ sourceID: String) throws {
        let segments = sourceID.split(separator: "/", omittingEmptySubsequences: false)
        guard !sourceID.isEmpty,
              !sourceID.hasPrefix("/"),
              sourceID == sourceID.trimmingCharacters(in: .whitespacesAndNewlines),
              sourceID.lengthOfBytes(using: .utf8) <= AppDataLimits.maximumSourceIDBytes,
              segments.allSatisfy({ segment in
                  !segment.isEmpty && segment != "." && segment != ".."
                      && segment.unicodeScalars.allSatisfy(isSafeSourceScalar)
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android App Data source token is invalid.",
                details: [.init(key: "field", value: "sourceId")],
            )
        }
    }

    static func validateApplicationID(_ applicationID: String) throws {
        guard !applicationID.isEmpty,
              applicationID.utf8.count <= 255,
              applicationID.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII && (
                      CharacterSet.alphanumerics.contains(scalar)
                          || scalar == "." || scalar == "_" || scalar == "-"
                  )
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android App Data application ID is invalid.",
                details: [.init(key: "field", value: "applicationId")],
            )
        }
    }

    static func safeRemoteNames(_ block: String) -> [String] {
        block.split(whereSeparator: \Character.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { name in
                !name.isEmpty && name != "." && name != ".."
                    && name.utf8.count <= AppDataLimits.maximumNameBytes
                    && !name.contains("/")
                    && name.unicodeScalars.allSatisfy(isSafeSourceScalar)
            }
    }

    private static func isSafeSourceScalar(_ scalar: UnicodeScalar) -> Bool {
        guard scalar.isASCII else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
            || scalar == "." || scalar == "_" || scalar == "-" || scalar == " "
    }
}

enum AndroidAppDataSourceReference: Sendable, Hashable {
    case sharedPreferences
    case asyncStorage
    case database(fileName: String)
    case mmkv(fileName: String)

    static func parse(_ sourceID: String) throws -> AndroidAppDataSourceReference {
        try AndroidAppDataSourceToken.validate(sourceID)
        if sourceID == "shared_prefs" { return .sharedPreferences }
        if sourceID == "databases/RKStorage" { return .asyncStorage }

        let segments = sourceID.split(separator: "/", omittingEmptySubsequences: false)
        if segments.count == 2, segments[0] == "databases" {
            let fileName = String(segments[1])
            guard !fileName.hasSuffix("-wal"),
                  !fileName.hasSuffix("-shm"),
                  !fileName.hasSuffix("-journal")
            else { throw unknown(sourceID) }
            return .database(fileName: fileName)
        }
        if segments.count == 3, segments[0] == "files", segments[1] == "mmkv" {
            let fileName = String(segments[2])
            guard !fileName.hasPrefix("."), !fileName.hasSuffix(".crc") else {
                throw unknown(sourceID)
            }
            return .mmkv(fileName: fileName)
        }
        throw unknown(sourceID)
    }

    private static func unknown(_ sourceID: String) -> TrailError {
        TrailError(
            code: .targetNotFound,
            message: "The requested Android App Data source is not provider-issued.",
            details: [.init(key: "sourceId", value: sourceID)],
        )
    }
}

enum AndroidAppDataTextLimit {
    static func truncate(_ value: String) -> (value: String, truncated: Bool) {
        let data = Data(value.utf8)
        guard data.count > AppDataLimits.maximumCellBytes else { return (value, false) }
        let suffix = Data("…".utf8)
        var prefix = Data(data.prefix(AppDataLimits.maximumCellBytes - suffix.count))
        while String(data: prefix, encoding: .utf8) == nil, !prefix.isEmpty {
            prefix.removeLast()
        }
        return ((String(data: prefix, encoding: .utf8) ?? "") + "…", true)
    }
}

enum AndroidSharedPreferencesParser {
    struct ParseResult: Sendable, Hashable {
        let entries: [AppDataEntry]
        let truncated: Bool
    }

    static func parse(_ data: Data) throws -> ParseResult {
        guard data.range(of: Data("<!DOCTYPE".utf8)) == nil,
              data.range(of: Data("<!ENTITY".utf8)) == nil
        else {
            throw AndroidAppDataParsingError.malformedSharedPreferences
        }
        let delegate = SharedPreferencesDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        guard parser.parse() else {
            throw AndroidAppDataParsingError.malformedSharedPreferences
        }
        return delegate.result
    }
}

enum AndroidAppDataParsingError: Error {
    case malformedSharedPreferences
}

private final class SharedPreferencesDelegate: NSObject, XMLParserDelegate {
    private var values: [String: AppDataEntry] = [:]
    private var currentStringKey: String?
    private var currentStringValue = ""
    private var currentStringTruncated = false
    private(set) var truncated = false

    var result: AndroidSharedPreferencesParser.ParseResult {
        AndroidSharedPreferencesParser.ParseResult(
            entries: values.keys.sorted().compactMap { values[$0] },
            truncated: truncated,
        )
    }

    func parser(
        _: XMLParser,
        didStartElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
        attributes attributeDict: [String: String] = [:],
    ) {
        guard let key = attributeDict["name"] else { return }
        if elementName == "string" {
            currentStringKey = key
            currentStringValue = ""
            currentStringTruncated = false
            return
        }
        guard ["int", "long", "float", "boolean"].contains(elementName),
              let value = attributeDict["value"]
        else { return }
        add(key: key, value: value, type: elementName)
    }

    func parser(_: XMLParser, foundCharacters string: String) {
        guard currentStringKey != nil, !currentStringTruncated else { return }
        let bounded = AndroidAppDataTextLimit.truncate(currentStringValue + string)
        currentStringValue = bounded.value
        currentStringTruncated = bounded.truncated
    }

    func parser(
        _: XMLParser,
        didEndElement elementName: String,
        namespaceURI _: String?,
        qualifiedName _: String?,
    ) {
        guard elementName == "string", let key = currentStringKey else { return }
        add(
            key: key,
            value: currentStringValue,
            type: "string",
            alreadyTruncated: currentStringTruncated,
        )
        currentStringKey = nil
        currentStringValue = ""
        currentStringTruncated = false
    }

    private func add(
        key: String,
        value: String,
        type: String,
        alreadyTruncated: Bool = false,
    ) {
        guard key.utf8.count <= AppDataLimits.maximumNameBytes else {
            truncated = true
            return
        }
        guard values[key] != nil || values.count < AppDataLimits.maximumEntriesPerGroup else {
            truncated = true
            return
        }
        let bounded = AndroidAppDataTextLimit.truncate(value)
        values[key] = AppDataEntry(
            key: key,
            value: bounded.value,
            type: type,
            truncated: bounded.truncated || alreadyTruncated,
        )
        truncated = truncated || bounded.truncated || alreadyTruncated
    }
}
