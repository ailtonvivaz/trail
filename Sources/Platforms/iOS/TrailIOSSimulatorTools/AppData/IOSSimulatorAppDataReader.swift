import Crypto
import Foundation
import TrailLogging
import TrailRuntime
import TrailTools

struct IOSSimulatorAppDataReader: Sendable {
    let containerURL: URL
    let applicationID: String

    func listSources() throws -> AppDataSourceListPayload {
        try Task.checkCancellation()
        var sources: [AppDataSource] = []

        let preferencesID = "Library/Preferences/\(applicationID).plist"
        if FileManager.default.fileExists(atPath: sourceURL(preferencesID).path) {
            sources.append(.init(kind: .userDefaults, name: "UserDefaults", sourceID: preferencesID))
        }

        let asyncCandidates = [
            ("Documents/RCTAsyncLocalStorage_V1", "AsyncStorage (legacy)"),
            ("Library/Application Support/\(applicationID)/RCTAsyncLocalStorage_V1", "AsyncStorage"),
        ]
        let availableAsync = asyncCandidates.filter {
            FileManager.default.fileExists(atPath: sourceURL($0.0).appendingPathComponent("manifest.json").path)
        }
        for candidate in availableAsync {
            sources.append(.init(
                kind: .asyncStorage,
                name: availableAsync.count == 1 ? "AsyncStorage" : candidate.1,
                sourceID: candidate.0
            ))
        }

        var scan = ContainerScan()
        for root in ["Documents", "Library"] {
            try walk(relativeDirectory: root, depth: 1, scan: &scan)
        }

        for relativePath in scan.sqliteFiles.sorted() {
            try Task.checkCancellation()
            do {
                let source = try withSQLiteSnapshot(sourceURL(relativePath)) { database in
                    let kind = try IOSSimulatorSQLiteReader.classify(database)
                    return AppDataSource(
                        kind: IOSSimulatorSQLiteReader.sourceKind(kind),
                        name: "\(IOSSimulatorSQLiteReader.sourceLabel(kind)) (\(URL(fileURLWithPath: relativePath).lastPathComponent))",
                        sourceID: relativePath
                    )
                }
                sources.append(source)
            } catch {
                AppDataNativeLog.reader.debug(
                    "Skipping App Data database \(relativePath, privacy: .private); cause=\(error: error)"
                )
            }
        }

        for directory in scan.mmkvDirectories.sorted() {
            try Task.checkCancellation()
            let directoryURL = sourceURL(directory)
            do {
                let files = try FileManager.default.contentsOfDirectory(
                    at: directoryURL,
                    includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                ).sorted { $0.lastPathComponent < $1.lastPathComponent }
                for file in files {
                    let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true,
                          values.isSymbolicLink != true,
                          !file.lastPathComponent.hasSuffix(".crc")
                    else { continue }
                    sources.append(.init(
                        kind: .mmkv,
                        name: "MMKV (\(file.lastPathComponent))",
                        sourceID: "\(directory)/\(file.lastPathComponent)"
                    ))
                }
            } catch {
                AppDataNativeLog.reader.debug(
                    "Skipping MMKV directory \(directory, privacy: .private); cause=\(error: error)"
                )
            }
        }

        sources.sort { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.sourceID < rhs.sourceID
        }
        let truncated = sources.count > AppDataLimits.maximumSources
        let retained = Array(sources.prefix(AppDataLimits.maximumSources))
        let note: String? = retained.isEmpty
            ? "No persisted App Data is available yet. Run the application and try again."
            : truncated ? "The App Data source list reached its supported bound." : nil
        return AppDataSourceListPayload(sources: retained, note: note, truncated: truncated)
    }

    func readContent(sourceID: String) throws -> AppDataContent {
        try Task.checkCancellation()
        let url = try validatedExistingSourceURL(sourceID)
        if sourceID == "Library/Preferences/\(applicationID).plist" {
            return try readUserDefaults(url)
        }
        if url.lastPathComponent == "RCTAsyncLocalStorage_V1" {
            return try readAsyncStorage(url)
        }
        if sourceID.split(separator: "/").contains("mmkv") {
            return readMMKV(url)
        }
        if IOSSimulatorSQLiteReader.isSQLiteFile(url) {
            return try withSQLiteSnapshot(url) { database in
                let kind = try IOSSimulatorSQLiteReader.classify(database)
                let metadata = try IOSSimulatorSQLiteReader.tableMetadata(database: database, kind: kind)
                return .tables(tables: metadata.tables, note: nil, truncated: metadata.truncated)
            }
        }
        throw TrailError(
            code: .targetNotFound,
            message: "The requested App Data source is not recognized.",
            details: [.init(key: "sourceId", value: sourceID)]
        )
    }

    func readTable(
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool
    ) throws -> AppDataTablePage {
        try Task.checkCancellation()
        let url = try validatedExistingSourceURL(sourceID)
        guard IOSSimulatorSQLiteReader.isSQLiteFile(url) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The requested App Data source is not a database.",
                details: [.init(key: "sourceId", value: sourceID)]
            )
        }
        return try withSQLiteSnapshot(url) { database in
            try IOSSimulatorSQLiteReader.readPage(
                database: database,
                kind: IOSSimulatorSQLiteReader.classify(database),
                table: table,
                offset: offset,
                limit: limit,
                includeInternal: includeInternal
            )
        }
    }
}

private extension IOSSimulatorAppDataReader {
    struct ContainerScan {
        var sqliteFiles: [String] = []
        var mmkvDirectories: [String] = []
        var visitedEntries = 0
    }

    static let maximumWalkDepth = 5
    static let maximumWalkEntries = 20_000
    static let skippedDirectories: Set<String> = [
        "WebKit", "Cookies", "Saved Application State", "SplashBoard",
    ]
    static let skippedFiles: Set<String> = ["Cache.db"]

    func walk(relativeDirectory: String, depth: Int, scan: inout ContainerScan) throws {
        guard depth <= Self.maximumWalkDepth,
              scan.visitedEntries < Self.maximumWalkEntries
        else { return }
        let directory = sourceURL(relativeDirectory)
        let entries: [URL]
        do {
            entries = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            AppDataNativeLog.reader.debug(
                "Could not scan App Data directory \(relativeDirectory, privacy: .private); cause=\(error: error)"
            )
            return
        }

        for entry in entries {
            try Task.checkCancellation()
            guard scan.visitedEntries < Self.maximumWalkEntries else { return }
            scan.visitedEntries += 1
            let name = entry.lastPathComponent
            let relativePath = "\(relativeDirectory)/\(name)"
            let values: URLResourceValues
            do {
                values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
            } catch {
                AppDataNativeLog.reader.debug(
                    "Could not inspect App Data entry \(relativePath, privacy: .private); cause=\(error: error)"
                )
                continue
            }
            guard values.isSymbolicLink != true else { continue }
            if values.isDirectory == true {
                guard !Self.skippedDirectories.contains(name),
                      !name.hasPrefix("com.apple."),
                      name != "RCTAsyncLocalStorage_V1"
                else { continue }
                if name == "mmkv" {
                    scan.mmkvDirectories.append(relativePath)
                } else {
                    try walk(relativeDirectory: relativePath, depth: depth + 1, scan: &scan)
                }
            } else if values.isRegularFile == true,
                      !Self.skippedFiles.contains(name),
                      !name.hasSuffix("-wal"),
                      !name.hasSuffix("-shm"),
                      !name.hasSuffix("-journal"),
                      IOSSimulatorSQLiteReader.isSQLiteFile(entry)
            {
                scan.sqliteFiles.append(relativePath)
            }
        }
    }

    func sourceURL(_ sourceID: String) -> URL {
        sourceID.split(separator: "/").reduce(containerURL) {
            $0.appendingPathComponent(String($1), isDirectory: false)
        }.standardizedFileURL
    }

    func validatedExistingSourceURL(_ sourceID: String) throws -> URL {
        let root = containerURL.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = sourceURL(sourceID).resolvingSymlinksInPath()
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path.hasPrefix(rootPrefix),
              FileManager.default.fileExists(atPath: candidate.path)
        else {
            throw TrailError(
                code: .targetNotFound,
                message: "The requested App Data source does not exist inside the application container.",
                details: [.init(key: "sourceId", value: sourceID)]
            )
        }
        return candidate
    }

    func readUserDefaults(_ url: URL) throws -> AppDataContent {
        do {
            let data = try boundedData(at: url)
            let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            var entries: [AppDataEntry] = []
            var truncated = false
            flattenPlist(plist, prefix: "", entries: &entries, truncated: &truncated)
            entries.sort { $0.key < $1.key }
            return .keyValue(
                groups: [AppDataGroup(name: url.lastPathComponent, entries: entries, truncated: truncated)],
                note: nil,
                truncated: truncated
            )
        } catch let error as TrailError {
            throw error
        } catch {
            AppDataNativeLog.reader.debug(
                "Could not read UserDefaults at \(url.path, privacy: .private); cause=\(error: error)"
            )
            return .keyValue(
                groups: [],
                note: "No UserDefaults have been persisted yet. Run the application and try again.",
                truncated: false
            )
        }
    }

    func flattenPlist(
        _ value: Any,
        prefix: String,
        entries: inout [AppDataEntry],
        truncated: inout Bool
    ) {
        guard entries.count < AppDataLimits.maximumEntriesPerGroup else {
            truncated = true
            return
        }
        if let dictionary = value as? [String: Any] {
            for key in dictionary.keys.sorted() {
                guard let nested = dictionary[key] else { continue }
                flattenPlist(
                    nested,
                    prefix: prefix.isEmpty ? key : "\(prefix).\(key)",
                    entries: &entries,
                    truncated: &truncated
                )
            }
            return
        }
        let rendered = displayPlistValue(value)
        let bounded = AppDataTextLimit.truncate(rendered.value)
        entries.append(.init(
            key: prefix,
            value: bounded.value,
            type: rendered.type,
            truncated: bounded.truncated
        ))
        if bounded.truncated { truncated = true }
    }

    func displayPlistValue(_ value: Any) -> (value: String, type: String?) {
        if let value = value as? Bool { return (String(value), "boolean") }
        if let value = value as? String { return (value, "string") }
        if let value = value as? Date { return (ISO8601DateFormatter().string(from: value), "date") }
        if let value = value as? Data {
            let preview = value.prefix(24).map { String(format: "%02x", $0) }.joined()
            return ("<data 0x\(preview)\(value.count > 24 ? "…" : "") (\(value.count) bytes)>", "data")
        }
        if let value = value as? [Any] {
            let normalized = value.map(normalizedPlistJSONValue)
            do {
                let data = try JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys])
                return (String(data: data, encoding: .utf8) ?? String(describing: value), "array")
            } catch {
                AppDataNativeLog.reader.debug(
                    "Could not serialize a UserDefaults array; cause=\(error: error)"
                )
                return (String(describing: value), "array")
            }
        }
        if let value = value as? NSNumber { return (value.stringValue, "number") }
        return (String(describing: value), String(describing: type(of: value)))
    }

    func normalizedPlistJSONValue(_ value: Any) -> Any {
        if let value = value as? Date { return ISO8601DateFormatter().string(from: value) }
        if let value = value as? Data {
            let preview = value.prefix(24).map { String(format: "%02x", $0) }.joined()
            return "<data 0x\(preview)\(value.count > 24 ? "…" : "") (\(value.count) bytes)>"
        }
        if let value = value as? [Any] { return value.map(normalizedPlistJSONValue) }
        if let value = value as? [String: Any] {
            return value.mapValues(normalizedPlistJSONValue)
        }
        return value
    }

    func readAsyncStorage(_ directory: URL) throws -> AppDataContent {
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let json = try JSONSerialization.jsonObject(with: boundedData(at: manifestURL))
        guard let manifest = json as? [String: Any] else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The AsyncStorage manifest is invalid.",
                details: [.init(key: "sourceId", value: directory.lastPathComponent)]
            )
        }
        var entries: [AppDataEntry] = []
        var truncated = false
        for key in manifest.keys.sorted() {
            guard entries.count < AppDataLimits.maximumEntriesPerGroup else {
                truncated = true
                break
            }
            let raw: String
            if manifest[key] is NSNull {
                let valueURL = directory.appendingPathComponent(md5Hex(key))
                do {
                    raw = String(decoding: try boundedData(at: valueURL), as: UTF8.self)
                } catch {
                    AppDataNativeLog.reader.debug(
                        "AsyncStorage value file is missing for key \(key, privacy: .private); cause=\(error: error)"
                    )
                    raw = "(value file is missing)"
                }
            } else if let value = manifest[key] as? String {
                raw = value
            } else {
                let data = try JSONSerialization.data(withJSONObject: manifest[key] as Any, options: [.sortedKeys])
                raw = String(decoding: data, as: UTF8.self)
            }
            let bounded = AppDataTextLimit.truncate(raw)
            entries.append(.init(key: key, value: bounded.value, type: "string", truncated: bounded.truncated))
            if bounded.truncated { truncated = true }
        }
        return .keyValue(
            groups: [.init(name: "manifest.json", entries: entries, truncated: truncated)],
            note: nil,
            truncated: truncated
        )
    }

    func readMMKV(_ url: URL) -> AppDataContent {
        do {
            let parsed = try IOSSimulatorMMKVReader.parse(boundedData(at: url))
            let retained = Array(parsed.prefix(AppDataLimits.maximumEntriesPerGroup))
            let truncated = parsed.count > retained.count || retained.contains(where: \.truncated)
            return .keyValue(
                groups: [.init(name: url.lastPathComponent, entries: retained, truncated: truncated)],
                note: nil,
                truncated: truncated
            )
        } catch {
            AppDataNativeLog.reader.debug(
                "Could not parse MMKV source \(url.path, privacy: .private); cause=\(error: error)"
            )
            return .keyValue(
                groups: [],
                note: "MMKV is encrypted, corrupted, or uses an unsupported format version.",
                truncated: false
            )
        }
    }

    func boundedData(at url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let size = values.fileSize,
              size <= AppDataLimits.maximumFileBytes
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The App Data source exceeds the supported file bound.",
                details: [.init(key: "sourceId", value: url.lastPathComponent)]
            )
        }
        return try Data(contentsOf: url, options: [.mappedIfSafe])
    }

    func md5Hex(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func withSQLiteSnapshot<Result>(
        _ source: URL,
        operation: (SQLiteReadOnlyDatabase) throws -> Result
    ) throws -> Result {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-appdata-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                AppDataNativeLog.reader.debug(
                    "Could not remove App Data snapshot \(directory.path, privacy: .private); cause=\(error: error)"
                )
            }
        }
        let copied = directory.appendingPathComponent("db.sqlite")
        try FileManager.default.copyItem(at: source, to: copied)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: source.path + suffix)
            guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
            do {
                try FileManager.default.copyItem(
                    at: sidecar,
                    to: URL(fileURLWithPath: copied.path + suffix)
                )
            } catch {
                AppDataNativeLog.reader.debug(
                    "SQLite sidecar disappeared during App Data snapshot \(sidecar.path, privacy: .private); cause=\(error: error)"
                )
            }
        }
        return try operation(SQLiteReadOnlyDatabase(path: copied.path))
    }
}
