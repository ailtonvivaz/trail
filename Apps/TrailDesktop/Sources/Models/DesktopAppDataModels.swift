import Foundation

struct DesktopAppDataTarget: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
}

enum DesktopAppDataSourceKind: String, CaseIterable, Hashable, Sendable {
    case userDefaults
    case asyncStorage
    case sqlite
    case room
    case coreData
    case mmkv
    case file

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .userDefaults: "app_data.kind.user_defaults"
        case .asyncStorage: "app_data.kind.async_storage"
        case .sqlite: "app_data.kind.sqlite"
        case .room: "app_data.kind.room"
        case .coreData: "app_data.kind.core_data"
        case .mmkv: "app_data.kind.mmkv"
        case .file: "instance.data.file"
        }
    }
}

struct DesktopAppDataSource: Identifiable, Hashable, Sendable {
    let id: String
    let kind: DesktopAppDataSourceKind
    let name: String
}

struct DesktopAppDataSourceCatalog: Hashable, Sendable {
    let target: DesktopAppDataTarget
    let sessionID: String
    let generation: UInt64
    let sources: [DesktopAppDataSource]
    let note: String?
    let truncated: Bool
    let correlationID: String
}

struct DesktopAppDataEntry: Identifiable, Hashable, Sendable {
    let id: Int
    let key: String
    let value: String
    let type: String?
    let truncated: Bool
}

struct DesktopAppDataGroup: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let entries: [DesktopAppDataEntry]
    let truncated: Bool
}

struct DesktopAppDataTable: Identifiable, Hashable, Sendable {
    let id: String
    let rowCount: Int64
    var rowCountIsLowerBound = false
    let isInternal: Bool
}

enum DesktopAppDataContentKind: Hashable, Sendable {
    case keyValue
    case tables
}

struct DesktopAppDataContent: Hashable, Sendable {
    let target: DesktopAppDataTarget
    let sessionID: String
    let generation: UInt64
    let sourceID: String
    let kind: DesktopAppDataContentKind
    let groups: [DesktopAppDataGroup]
    let tables: [DesktopAppDataTable]
    let note: String?
    let truncated: Bool
    let correlationID: String

    var visibleTables: [DesktopAppDataTable] {
        tables.filter { !$0.isInternal }
    }

    var hiddenInternalTableCount: Int {
        tables.count - visibleTables.count
    }

    var isEmpty: Bool {
        switch kind {
        case .keyValue: groups.allSatisfy { $0.entries.isEmpty }
        case .tables: visibleTables.isEmpty
        }
    }
}

struct DesktopAppDataTableRow: Identifiable, Hashable, Sendable {
    let id: Int
    let values: [String]
}

struct DesktopAppDataTablePage: Hashable, Sendable {
    let target: DesktopAppDataTarget
    let sessionID: String
    let generation: UInt64
    let sourceID: String
    let tableID: String
    let columns: [String]
    let rows: [DesktopAppDataTableRow]
    let totalRows: Int64
    var totalRowsIsLowerBound = false
    let offset: Int
    let truncated: Bool
    let note: String?
    let correlationID: String

    var hasPreviousPage: Bool { offset > 0 }

    var hasNextPage: Bool {
        Int64(offset + rows.count) < totalRows
    }
}

struct DesktopAppDataCapability: Hashable, Sendable {
    let listSources: DesktopToolOperationAvailability
    let readContent: DesktopToolOperationAvailability
    let readTable: DesktopToolOperationAvailability

    var isDegraded: Bool {
        listSources.status == .degraded
            || readContent.status == .degraded
            || readTable.status == .degraded
    }
}

enum DesktopAppDataPresentationState: Hashable, Sendable {
    case inactive
    case requiresApplication
    case loading
    case ready
    case empty
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum DesktopAppDataLoadState: Hashable, Sendable {
    case idle
    case loading
    case ready
    case empty
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum DesktopAppDataServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)

    var technicalCode: String {
        switch self {
        case let .invalidResponse(code): code
        }
    }
}

extension DesktopToolOperationAvailability {
    var isUsable: Bool { status != .unavailable }
}
