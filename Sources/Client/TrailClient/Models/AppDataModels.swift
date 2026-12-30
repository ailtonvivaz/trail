import Foundation

public enum AppDataSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case userDefaults
    case asyncStorage
    case sqlite
    case room
    case coreData
    case mmkv
    case file
}

public struct AppDataSource: Codable, Hashable, Sendable {
    public let kind: AppDataSourceKind
    public let name: String
    public let sourceID: String

    public init(kind: AppDataSourceKind, name: String, sourceID: String) {
        self.kind = kind
        self.name = name
        self.sourceID = sourceID
    }

    private enum CodingKeys: String, CodingKey { case kind, name; case sourceID = "sourceId" }
}

public struct AppDataEntry: Codable, Hashable, Sendable {
    public let key: String
    public let value: String
    public let type: String?
    public let truncated: Bool

    public init(key: String, value: String, type: String? = nil, truncated: Bool = false) {
        self.key = key; self.value = value; self.type = type; self.truncated = truncated
    }
}

public struct AppDataGroup: Codable, Hashable, Sendable {
    public let name: String
    public let entries: [AppDataEntry]
    public let truncated: Bool

    public init(name: String, entries: [AppDataEntry], truncated: Bool = false) {
        self.name = name; self.entries = entries; self.truncated = truncated
    }
}

public struct AppDataTable: Codable, Hashable, Sendable {
    public let name: String
    public let rowCount: Int64
    public let rowCountIsLowerBound: Bool?
    public let isInternal: Bool

    public init(name: String, rowCount: Int64, rowCountIsLowerBound: Bool? = nil, isInternal: Bool = false) {
        self.rowCountIsLowerBound = rowCountIsLowerBound
        self.name = name; self.rowCount = rowCount; self.isInternal = isInternal
    }

    private enum CodingKeys: String, CodingKey { case name, rowCount, rowCountIsLowerBound; case isInternal = "internal" }
}

public enum AppDataContentKind: String, Codable, Hashable, Sendable {
    case keyValue
    case tables
}

public struct AppDataSourceList: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sources: [AppDataSource]
    public let note: String?
    public let truncated: Bool
    public let metadata: ResponseMetadata

    public init(
        deviceID: String, sessionID: String, generation: UInt64, applicationID: String,
        sources: [AppDataSource], note: String? = nil, truncated: Bool = false,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID; self.sessionID = sessionID; self.generation = generation
        self.applicationID = applicationID; self.sources = sources; self.note = note
        self.truncated = truncated; self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId", sessionID = "sessionId", generation
        case applicationID = "applicationId", sources, note, truncated, metadata
    }
}

public struct AppDataContentResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sourceID: String
    public let kind: AppDataContentKind
    public let groups: [AppDataGroup]
    public let tables: [AppDataTable]
    public let note: String?
    public let truncated: Bool
    public let metadata: ResponseMetadata

    public init(
        deviceID: String, sessionID: String, generation: UInt64, applicationID: String,
        sourceID: String, kind: AppDataContentKind, groups: [AppDataGroup] = [],
        tables: [AppDataTable] = [], note: String? = nil, truncated: Bool = false,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID; self.sessionID = sessionID; self.generation = generation
        self.applicationID = applicationID; self.sourceID = sourceID; self.kind = kind
        self.groups = groups; self.tables = tables; self.note = note
        self.truncated = truncated; self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId", sessionID = "sessionId", generation
        case applicationID = "applicationId", sourceID = "sourceId"
        case kind, groups, tables, note, truncated, metadata
    }
}

public struct AppDataTableResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sourceID: String
    public let table: String
    public let columns: [String]
    public let rows: [[String]]
    public let totalRows: Int64
    public let totalRowsIsLowerBound: Bool?
    public let offset: Int
    public let truncated: Bool
    public let note: String?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String, sessionID: String, generation: UInt64, applicationID: String,
        sourceID: String, table: String, columns: [String], rows: [[String]],
        totalRows: Int64, totalRowsIsLowerBound: Bool? = nil, offset: Int, truncated: Bool = false, note: String? = nil,
        metadata: ResponseMetadata
    ) {
        self.deviceID = deviceID; self.sessionID = sessionID; self.generation = generation
        self.applicationID = applicationID; self.sourceID = sourceID; self.table = table
        self.totalRowsIsLowerBound = totalRowsIsLowerBound
        self.columns = columns; self.rows = rows; self.totalRows = totalRows
        self.offset = offset; self.truncated = truncated; self.note = note
        self.metadata = metadata
    }

    private enum CodingKeys: String, CodingKey {
        case deviceID = "deviceId", sessionID = "sessionId", generation
        case applicationID = "applicationId", sourceID = "sourceId"
        case table, columns, rows, totalRows, totalRowsIsLowerBound, offset, truncated, note, metadata
    }
}

public enum AppDataClientLimits {
    public static let defaultPageLimit = 100
    public static let maximumPageLimit = 500
}

enum AppDataClientContract {
    static func validateApplicationID(_ value: String) throws {
        guard canonical(value, maximumBytes: 255), value.unicodeScalars.allSatisfy({ scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar)
                || scalar == "." || scalar == "_" || scalar == "-")
        }) else { throw invalid("applicationId") }
    }

    static func validateSourceID(_ value: String) throws {
        let segments = value.split(separator: "/", omittingEmptySubsequences: false)
        guard canonical(value, maximumBytes: 4_096),
              !value.hasPrefix("/"),
              segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw invalid("sourceId") }
    }

    static func validateTable(_ value: String, offset: Int, limit: Int) throws {
        guard canonical(value, maximumBytes: 255) else { throw invalid("table") }
        guard offset >= 0 else { throw invalid("offset") }
        guard (1 ... AppDataClientLimits.maximumPageLimit).contains(limit) else {
            throw invalid("limit")
        }
    }

    private static func canonical(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.utf8.count <= maximumBytes
    }

    private static func invalid(_ field: String) -> TrailClientError {
        TrailClientError(
            code: .invalidArgument,
            message: "The App Data request is invalid.",
            details: [.init(key: "field", value: field)]
        )
    }
}
