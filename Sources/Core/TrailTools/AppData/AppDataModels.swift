import Foundation
import TrailRuntime

public enum AppDataSourceKind: String, Codable, Hashable, Sendable, CaseIterable {
    case userDefaults
    case asyncStorage
    case sqlite
    case room
    case coreData
    case mmkv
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
}

public struct AppDataEntry: Codable, Hashable, Sendable {
    public let key: String
    public let value: String
    public let type: String?
    public let truncated: Bool

    public init(key: String, value: String, type: String? = nil, truncated: Bool = false) {
        self.key = key
        self.value = value
        self.type = type
        self.truncated = truncated
    }
}

public struct AppDataGroup: Codable, Hashable, Sendable {
    public let name: String
    public let entries: [AppDataEntry]
    public let truncated: Bool

    public init(name: String, entries: [AppDataEntry], truncated: Bool = false) {
        self.name = name
        self.entries = entries
        self.truncated = truncated
    }
}

public struct AppDataTable: Codable, Hashable, Sendable {
    public let name: String
    public let rowCount: Int64
    public let isInternal: Bool

    public init(name: String, rowCount: Int64, isInternal: Bool = false) {
        self.name = name
        self.rowCount = rowCount
        self.isInternal = isInternal
    }
}

public enum AppDataContent: Hashable, Sendable {
    case keyValue(groups: [AppDataGroup], note: String?, truncated: Bool)
    case tables(tables: [AppDataTable], note: String?, truncated: Bool)
}

public struct AppDataTablePage: Codable, Hashable, Sendable {
    public let columns: [String]
    public let rows: [[String]]
    public let totalRows: Int64
    public let offset: Int
    public let truncated: Bool
    public let note: String?

    public init(
        columns: [String],
        rows: [[String]],
        totalRows: Int64,
        offset: Int,
        truncated: Bool = false,
        note: String? = nil
    ) {
        self.columns = columns
        self.rows = rows
        self.totalRows = totalRows
        self.offset = offset
        self.truncated = truncated
        self.note = note
    }
}

public enum AppDataLimits {
    public static let defaultPageLimit = 100
    public static let maximumPageLimit = 500
    public static let maximumCellBytes = 4 * 1_024
    public static let maximumSourceIDBytes = 4 * 1_024
    public static let maximumFileBytes = 32 * 1_024 * 1_024
    public static let maximumSources = 512
    public static let maximumGroups = 256
    public static let maximumEntriesPerGroup = 10_000
    public static let maximumTables = 2_048
    public static let maximumColumns = 512
    public static let maximumNameBytes = 1_024
    public static let maximumNoteBytes = 4 * 1_024
}

public struct AppDataListSourcesRequest: Hashable, Sendable {
    public let applicationID: String

    public init(applicationID: String) throws {
        try AppDataContract.validateApplicationID(applicationID)
        self.applicationID = applicationID
    }
}

public struct AppDataReadContentRequest: Hashable, Sendable {
    public let applicationID: String
    public let sourceID: String

    public init(applicationID: String, sourceID: String) throws {
        try AppDataContract.validateApplicationID(applicationID)
        try AppDataContract.validateSourceID(sourceID)
        self.applicationID = applicationID
        self.sourceID = sourceID
    }
}

public struct AppDataReadTableRequest: Hashable, Sendable {
    public let applicationID: String
    public let sourceID: String
    public let table: String
    public let offset: Int
    public let limit: Int
    public let includeInternal: Bool

    public init(
        applicationID: String,
        sourceID: String,
        table: String,
        offset: Int = 0,
        limit: Int = AppDataLimits.defaultPageLimit,
        includeInternal: Bool = false
    ) throws {
        try AppDataContract.validateApplicationID(applicationID)
        try AppDataContract.validateSourceID(sourceID)
        try AppDataContract.validateTable(table)
        guard offset >= 0 else {
            throw AppDataContract.invalid(field: "offset", message: "App Data offset must be non-negative.")
        }
        guard (1 ... AppDataLimits.maximumPageLimit).contains(limit) else {
            throw AppDataContract.invalid(
                field: "limit",
                message: "App Data page limit must be between 1 and \(AppDataLimits.maximumPageLimit)."
            )
        }
        self.applicationID = applicationID
        self.sourceID = sourceID
        self.table = table
        self.offset = offset
        self.limit = limit
        self.includeInternal = includeInternal
    }
}

public struct AppDataSourceListPayload: Hashable, Sendable {
    public let sources: [AppDataSource]
    public let note: String?
    public let truncated: Bool

    public init(sources: [AppDataSource], note: String? = nil, truncated: Bool = false) {
        self.sources = sources
        self.note = note
        self.truncated = truncated
    }
}

public struct AppDataSourceListResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sources: [AppDataSource]
    public let note: String?
    public let truncated: Bool
}

public struct AppDataContentResult: Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sourceID: String
    public let content: AppDataContent
}

public struct AppDataTableResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let applicationID: String
    public let sourceID: String
    public let table: String
    public let page: AppDataTablePage
}

enum AppDataContract {
    static func validateApplicationID(_ value: String) throws {
        guard canonical(value, maximumBytes: 255), value.unicodeScalars.allSatisfy({ scalar in
            scalar.isASCII && (
                CharacterSet.alphanumerics.contains(scalar)
                    || scalar == "." || scalar == "_" || scalar == "-"
            )
        }) else {
            throw invalid(field: "applicationId", message: "The App Data application ID is invalid.")
        }
    }

    static func validateSourceID(_ value: String) throws {
        let segments = value.split(separator: "/", omittingEmptySubsequences: false)
        guard canonical(value, maximumBytes: AppDataLimits.maximumSourceIDBytes),
              !value.hasPrefix("/"),
              !segments.isEmpty,
              segments.allSatisfy({ segment in
                  !segment.isEmpty && segment != "." && segment != ".."
                      && segment.unicodeScalars.allSatisfy(isSafeSourceScalar)
              })
        else {
            throw invalid(field: "sourceId", message: "The App Data source ID is invalid.")
        }
    }

    static func validateTable(_ value: String) throws {
        guard canonical(value, maximumBytes: 255),
              value.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.controlCharacters.contains(scalar)
              })
        else {
            throw invalid(field: "table", message: "The App Data table name is invalid.")
        }
    }

    static func invalid(field: String, message: String) -> TrailError {
        TrailError(code: .invalidArgument, message: message, details: [.init(key: "field", value: field)])
    }

    private static func canonical(_ value: String, maximumBytes: Int) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.lengthOfBytes(using: .utf8) <= maximumBytes
    }

    private static func isSafeSourceScalar(_ scalar: UnicodeScalar) -> Bool {
        guard scalar.isASCII else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
            || scalar == "." || scalar == "_" || scalar == "-" || scalar == " "
    }
}
