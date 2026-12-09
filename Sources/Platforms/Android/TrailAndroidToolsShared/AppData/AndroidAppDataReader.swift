import Foundation
import TrailLogging
import TrailRuntime
import TrailTools

struct AndroidAppDataReader: Sendable {
    private static let discoverySeparator = "===TRAIL==="
    private static let maximumDiscoveryClassifications = 16

    let client: AndroidAppDataCommandClient
    let applicationID: String
    let temporaryDirectory: URL
    private let confirmSessionFence: @Sendable () async throws -> Void

    init(
        client: AndroidAppDataCommandClient,
        applicationID: String,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        confirmSessionFence: (@Sendable () async throws -> Void)? = nil,
    ) {
        self.client = client
        self.applicationID = applicationID
        self.temporaryDirectory = temporaryDirectory
        self.confirmSessionFence = confirmSessionFence ?? {
            try await client.verifyBootFence()
        }
    }

    func listSources() async throws -> AppDataSourceListPayload {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        let discovery = try await discover()
        var sources = discovery.sources
        var truncated = discovery.truncated

        let remainingSourceSlots = max(0, AppDataLimits.maximumSources - sources.count)
        let retainedSQLiteCandidates = discovery.sqliteCandidates.prefix(remainingSourceSlots)
        truncated = truncated || discovery.sqliteCandidates.count > retainedSQLiteCandidates.count
        for (index, relativePath) in retainedSQLiteCandidates.enumerated() {
            try Task.checkCancellation()
            let fileName = URL(fileURLWithPath: relativePath).lastPathComponent
            guard index < Self.maximumDiscoveryClassifications else {
                sources.append(AppDataSource(
                    kind: .sqlite,
                    name: "SQLite (\(fileName))",
                    sourceID: relativePath,
                ))
                continue
            }
            do {
                let kind = try await withSQLiteSnapshot(
                    relativeDatabasePath: relativePath,
                    requireStableSnapshot: false,
                ) { database in
                    try AndroidAppDataSQLiteReader.classify(database)
                }
                sources.append(AppDataSource(
                    kind: kind == .room ? .room : .sqlite,
                    name: "\(kind == .room ? "Room" : "SQLite") (\(fileName))",
                    sourceID: relativePath,
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                AndroidAppDataLog.reader.debug(
                    "Could not classify Android App Data database \(relativePath, privacy: .private); type=\(error: error), cause=\(String(describing: error), privacy: .private)"
                )
                sources.append(AppDataSource(
                    kind: .sqlite,
                    name: "SQLite (\(fileName))",
                    sourceID: relativePath,
                ))
            }
        }

        sources.sort { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue { return lhs.kind.rawValue < rhs.kind.rawValue }
            return lhs.sourceID < rhs.sourceID
        }
        truncated = truncated || sources.count > AppDataLimits.maximumSources
        let retained = Array(sources.prefix(AppDataLimits.maximumSources))
        let note: String? = if let discoveryNote = discovery.note {
            discoveryNote
        } else if retained.isEmpty {
            "No persisted App Data is available yet. Run the application and try again."
        } else if truncated {
            "The Android App Data source list reached its supported bound."
        } else {
            nil
        }
        try await confirmSessionFence()
        return AppDataSourceListPayload(sources: retained, note: note, truncated: truncated)
    }

    func readContent(sourceID: String) async throws -> AppDataContent {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        let source = try AndroidAppDataSourceReference.parse(sourceID)

        let content: AppDataContent
        switch source {
        case .sharedPreferences:
            content = try await readSharedPreferences()
        case .asyncStorage:
            content = try await withSQLiteSnapshot(relativeDatabasePath: sourceID) { database in
                try AndroidAppDataSQLiteReader.readAsyncStorage(database: database)
            }
        case let .mmkv(fileName):
            let data = try await client.readBinary(
                relativePath: sourceID,
                applicationID: applicationID,
            )
            do {
                let parsed = try AndroidAppDataMMKVReader.parse(data)
                content = .keyValue(
                    groups: [AppDataGroup(
                        name: fileName,
                        entries: parsed.entries,
                        truncated: parsed.truncated,
                    )],
                    note: nil,
                    truncated: parsed.truncated,
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                AndroidAppDataLog.reader.debug(
                    "Could not parse Android MMKV App Data \(sourceID, privacy: .private); type=\(error: error), cause=\(String(describing: error), privacy: .private)"
                )
                content = .keyValue(
                    groups: [],
                    note: AndroidAppDataMMKVReader.unreadableNote,
                    truncated: false,
                )
            }
        case .database:
            content = try await withSQLiteSnapshot(relativeDatabasePath: sourceID) { database in
                let metadata = try AndroidAppDataSQLiteReader.tableMetadata(database: database)
                return .tables(tables: metadata.tables, note: nil, truncated: metadata.truncated)
            }
        }

        try await confirmSessionFence()
        return content
    }

    func readTable(
        sourceID: String,
        table: String,
        offset: Int,
        limit: Int,
        includeInternal: Bool,
    ) async throws -> AppDataTablePage {
        try AndroidAppDataSourceToken.validateApplicationID(applicationID)
        let source = try AndroidAppDataSourceReference.parse(sourceID)
        switch source {
        case .database, .asyncStorage:
            // RKStorage remains queryable as SQLite despite its key-value projection.
            break
        case .sharedPreferences, .mmkv:
            throw TrailError(
                code: .invalidArgument,
                message: "The requested Android App Data source is not a database.",
                details: [.init(key: "sourceId", value: sourceID)],
            )
        }
        let page = try await withSQLiteSnapshot(relativeDatabasePath: sourceID) { database in
            try AndroidAppDataSQLiteReader.readPage(
                database: database,
                table: table,
                offset: offset,
                limit: limit,
                includeInternal: includeInternal,
            )
        }
        try await confirmSessionFence()
        return page
    }
}

extension AndroidAppDataReader {
    struct Discovery: Sendable {
        let sources: [AppDataSource]
        let sqliteCandidates: [String]
        let note: String?
        let truncated: Bool
    }

    func discover() async throws -> Discovery {
        // `adb shell` rebuilds its remote command from argv without preserving the
        // process-level argument boundaries. Keep the whole `run-as sh -c` command
        // in one adb argument and quote the nested script so every discovery probe
        // executes with the application's UID.
        let remoteCommand = AndroidAppDataShell.discoveryCommand(
            applicationID: applicationID,
            separator: Self.discoverySeparator,
        )
        let result = try await client.textResult(
            ["shell", remoteCommand],
            outputLimitBytes: 2 * 1024 * 1024,
            operation: "app-data-discovery",
        )
        guard result.termination.succeeded else {
            if !result.standardError.isEmpty {
                AndroidAppDataLog.reader.debug(
                    "Android App Data run-as discovery was denied for \(applicationID, privacy: .private); stderr=\(result.standardError, privacy: .private)"
                )
            }
            return Discovery(
                sources: [],
                sqliteCandidates: [],
                note: "The application is not debuggable, so Android denied read-only container access.",
                truncated: false,
            )
        }

        let blocks = result.standardOutput.components(separatedBy: Self.discoverySeparator)
        let preferencesBlock = blocks.indices.contains(0) ? blocks[0] : ""
        let databasesBlock = blocks.indices.contains(1) ? blocks[1] : ""
        let mmkvBlock = blocks.indices.contains(2) ? blocks[2] : ""
        let preferences = AndroidAppDataSourceToken.safeRemoteNames(preferencesBlock)
        let databases = AndroidAppDataSourceToken.safeRemoteNames(databasesBlock)
        let mmkvFiles = AndroidAppDataSourceToken.safeRemoteNames(mmkvBlock)
        var sources: [AppDataSource] = []
        var sqliteCandidates: [String] = []
        let listingBound = AppDataLimits.maximumSources + 1
        var truncated = [preferencesBlock, databasesBlock, mmkvBlock].contains {
            $0.split(whereSeparator: \Character.isNewline).count >= listingBound
        }

        func hasDiscoveryCapacity() -> Bool {
            sources.count + sqliteCandidates.count <= AppDataLimits.maximumSources
        }

        if preferences.contains(where: { $0.hasSuffix(".xml") }) {
            sources.append(AppDataSource(
                kind: .userDefaults,
                name: "SharedPreferences",
                sourceID: "shared_prefs",
            ))
        }
        for file in databases {
            if file.hasSuffix("-wal") || file.hasSuffix("-shm") || file.hasSuffix("-journal") {
                continue
            }
            let sourceID = "databases/\(file)"
            guard hasDiscoveryCapacity() else {
                truncated = true
                continue
            }
            if file == "RKStorage" {
                sources.append(AppDataSource(
                    kind: .asyncStorage,
                    name: "AsyncStorage",
                    sourceID: sourceID,
                ))
            } else {
                sqliteCandidates.append(sourceID)
            }
        }
        for file in mmkvFiles where !file.hasPrefix(".") && !file.hasSuffix(".crc") {
            guard hasDiscoveryCapacity() else {
                truncated = true
                continue
            }
            sources.append(AppDataSource(
                kind: .mmkv,
                name: "MMKV (\(file))",
                sourceID: "files/mmkv/\(file)",
            ))
        }
        return Discovery(
            sources: sources,
            sqliteCandidates: sqliteCandidates.sorted(),
            note: nil,
            truncated: truncated,
        )
    }

    func readSharedPreferences() async throws -> AppDataContent {
        let result = try await client.listContainerDirectory(
            "shared_prefs",
            applicationID: applicationID,
        )
        guard result.termination.succeeded else {
            return .keyValue(
                groups: [],
                note: "SharedPreferences is unavailable or Android denied run-as access.",
                truncated: false,
            )
        }

        let files = AndroidAppDataSourceToken.safeRemoteNames(result.standardOutput)
            .filter { $0.hasSuffix(".xml") }
            .sorted()
        var groups: [AppDataGroup] = []
        var truncated = files.count > AppDataLimits.maximumGroups
        var remainingInputBytes = AppDataLimits.maximumFileBytes
        var unreadableFiles = 0
        for file in files.prefix(AppDataLimits.maximumGroups) {
            try Task.checkCancellation()
            guard remainingInputBytes > 0 else {
                truncated = true
                break
            }
            do {
                let data = try await client.readBinary(
                    relativePath: "shared_prefs/\(file)",
                    applicationID: applicationID,
                    maximumBytes: remainingInputBytes,
                )
                remainingInputBytes -= data.count
                let parsed = try AndroidSharedPreferencesParser.parse(data)
                groups.append(AppDataGroup(
                    name: file,
                    entries: parsed.entries,
                    truncated: parsed.truncated,
                ))
                truncated = truncated || parsed.truncated
            } catch is CancellationError {
                throw CancellationError()
            } catch AndroidAppDataParsingError.malformedSharedPreferences {
                unreadableFiles += 1
                truncated = true
                AndroidAppDataLog.reader.debug(
                    "Skipping malformed SharedPreferences file \(file, privacy: .private)"
                )
            } catch let error as TrailError where error.code == .targetNotFound {
                unreadableFiles += 1
                truncated = true
                AndroidAppDataLog.reader.debug(
                    "SharedPreferences file disappeared during read \(file, privacy: .private); cause=\(error: error)"
                )
            } catch let error as TrailError
                where error.code == .capabilityUnavailable
                && error.details.contains(where: {
                    $0.key == "reason" && $0.value == "output_bound"
                })
            {
                unreadableFiles += 1
                truncated = true
                AndroidAppDataLog.reader.debug(
                    "SharedPreferences aggregate read bound reached at \(file, privacy: .private)"
                )
                break
            } catch let error as TrailError {
                throw error
            } catch {
                AndroidAppDataLog.reader.debug(
                    "Unexpected SharedPreferences parse failure \(file, privacy: .private); type=\(error: error), cause=\(String(describing: error), privacy: .private)"
                )
                throw error
            }
        }
        let note = unreadableFiles > 0
            ? "One or more SharedPreferences files could not be read completely."
            : nil
        return .keyValue(groups: groups, note: note, truncated: truncated)
    }

    func withSQLiteSnapshot<Result: Sendable>(
        relativeDatabasePath: String,
        requireStableSnapshot: Bool = true,
        _ operation: @escaping @Sendable (AndroidAppDataSQLiteDatabase) throws -> Result,
    ) async throws -> Result {
        guard AndroidAppDataSQLiteReader.isAvailable else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Trail host does not provide read-only SQLite support for Android App Data.",
            )
        }
        try AndroidAppDataSourceToken.validate(relativeDatabasePath)
        let snapshotDirectory = temporaryDirectory.appendingPathComponent(
            "trail-android-app-data-\(UUID().uuidString)",
            isDirectory: true,
        )
        try FileManager.default.createDirectory(
            at: snapshotDirectory,
            withIntermediateDirectories: false,
        )
        defer {
            do {
                try FileManager.default.removeItem(at: snapshotDirectory)
            } catch {
                AndroidAppDataLog.reader.debug(
                    "Could not remove Android App Data snapshot \(snapshotDirectory.path, privacy: .private); type=\(error: error), cause=\(String(describing: error), privacy: .private)"
                )
            }
        }

        let snapshot = try await captureSQLiteSnapshot(
            relativeDatabasePath: relativeDatabasePath,
            requireStableSnapshot: requireStableSnapshot,
        )
        guard AndroidAppDataSQLiteReader.hasSQLiteHeader(snapshot.database) else {
            throw TrailError(
                code: .targetNotFound,
                message: "The requested Android App Data source is not a SQLite database.",
                details: [.init(key: "sourceId", value: relativeDatabasePath)],
            )
        }
        let snapshotURL = snapshotDirectory.appendingPathComponent("db.sqlite")
        try snapshot.database.write(to: snapshotURL, options: .atomic)
        if let wal = snapshot.wal {
            try wal.write(
                to: snapshotDirectory.appendingPathComponent("db.sqlite-wal"),
                options: .atomic,
            )
        }
        if let journal = snapshot.journal {
            try journal.write(
                to: snapshotDirectory.appendingPathComponent("db.sqlite-journal"),
                options: .atomic,
            )
        }

        let task = Task.detached(priority: .userInitiated) {
            let database = try AndroidAppDataSQLiteDatabase(path: snapshotURL.path)
            return try operation(database)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    struct SQLiteSnapshot: Sendable, Equatable {
        let database: Data
        let wal: Data?
        let journal: Data?
    }

    func captureSQLiteSnapshot(
        relativeDatabasePath: String,
        requireStableSnapshot: Bool,
    ) async throws -> SQLiteSnapshot {
        var previous = try await captureSQLiteGeneration(
            relativeDatabasePath: relativeDatabasePath,
        )
        try await client.verifyBootFence()
        guard requireStableSnapshot else { return previous }

        for attempt in 1 ... 3 {
            try Task.checkCancellation()
            let current = try await captureSQLiteGeneration(
                relativeDatabasePath: relativeDatabasePath,
            )
            try await client.verifyBootFence()
            if current == previous { return current }
            AndroidAppDataLog.reader.debug(
                "Android App Data SQLite snapshot changed during capture; source=\(relativeDatabasePath, privacy: .private), attempt=\(attempt, privacy: .public)"
            )
            previous = current
        }
        throw TrailError(
            code: .capabilityUnavailable,
            message: "The Android App Data database changed too quickly to capture coherently.",
            retryable: true,
            details: [
                .init(key: "sourceId", value: relativeDatabasePath),
                .init(key: "reason", value: "unstable_snapshot"),
            ],
        )
    }

    func captureSQLiteGeneration(
        relativeDatabasePath: String,
    ) async throws -> SQLiteSnapshot {
        var remainingBytes = AppDataLimits.maximumFileBytes
        let database = try await client.readBinary(
            relativePath: relativeDatabasePath,
            applicationID: applicationID,
            maximumBytes: remainingBytes,
        )
        remainingBytes -= database.count
        let walResult = try await readOptionalSQLiteSidecar(
            relativePath: relativeDatabasePath + "-wal",
            remainingBytes: remainingBytes,
        )
        remainingBytes = walResult.remainingBytes
        let journalResult = try await readOptionalSQLiteSidecar(
            relativePath: relativeDatabasePath + "-journal",
            remainingBytes: remainingBytes,
        )
        return SQLiteSnapshot(
            database: database,
            wal: walResult.data,
            journal: journalResult.data,
        )
    }

    func readOptionalSQLiteSidecar(
        relativePath: String,
        remainingBytes: Int,
    ) async throws -> (data: Data?, remainingBytes: Int) {
        guard try await client.remoteFileExists(
            relativePath: relativePath,
            applicationID: applicationID,
        ) else { return (nil, remainingBytes) }
        guard remainingBytes > 0 else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android App Data SQLite snapshot exceeds the aggregate read bound.",
                details: [
                    .init(key: "sourceId", value: relativePath),
                    .init(key: "reason", value: "output_bound"),
                ],
            )
        }
        do {
            let data = try await client.readBinary(
                relativePath: relativePath,
                applicationID: applicationID,
                maximumBytes: remainingBytes,
            )
            return (data, remainingBytes - data.count)
        } catch let error as TrailError where error.code == .targetNotFound {
            AndroidAppDataLog.reader.debug(
                "Optional SQLite sidecar disappeared during App Data capture; source=\(relativePath, privacy: .private), cause=\(error: error)"
            )
            return (nil, remainingBytes)
        }
    }
}
