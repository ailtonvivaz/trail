import TrailRuntime

public enum PermissionKind: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    case location
    case camera
    case microphone
    case photos
    case contacts
    case calendar
    case reminders
    case motion
    case mediaLibrary = "media-library"
    case siri
    case notifications
    case tracking
    case bluetooth
    case speechRecognition = "speech-recognition"
    case faceID = "faceid"
    case health
    case localNetwork = "local-network"
    case phone
    case sms
    case storage
    case sensors
    case nearbyDevices = "nearby-devices"
    case unknown

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var label: String {
        switch self {
        case .location: "Location"
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .photos: "Photos"
        case .contacts: "Contacts"
        case .calendar: "Calendar"
        case .reminders: "Reminders"
        case .motion: "Motion & Fitness"
        case .mediaLibrary: "Media Library"
        case .siri: "Siri"
        case .notifications: "Notifications"
        case .tracking: "Tracking"
        case .bluetooth: "Bluetooth"
        case .speechRecognition: "Speech Recognition"
        case .faceID: "Face ID"
        case .health: "Health"
        case .localNetwork: "Local Network"
        case .phone: "Phone"
        case .sms: "SMS"
        case .storage: "Storage"
        case .sensors: "Sensors"
        case .nearbyDevices: "Nearby Devices"
        case .unknown: "Unknown"
        }
    }
}

public enum PermissionStatus: String, Codable, Hashable, Sendable, CaseIterable {
    case notDetermined = "not_determined"
    case denied
    case granted
    case grantedWhileUsing = "granted_while_using"
    case grantedAlways = "granted_always"
    case grantedLimited = "granted_limited"
    case grantedApproximate = "granted_approximate"
    case mixed
    case unknown
}

public enum PermissionChangeImpact: String, Codable, Hashable, Sendable {
    case none
    case appRestart = "app-restart"
    case springboardRestart = "springboard-restart"
}

public struct AppPermission: Codable, Hashable, Sendable {
    public let kind: PermissionKind
    public let label: String
    public let status: PermissionStatus
    public let settableStatuses: [PermissionStatus]
    public let nativeIdentifiers: [String]
    public let impacts: [PermissionStatus: PermissionChangeImpact]
    public let note: String?

    public init(
        kind: PermissionKind,
        status: PermissionStatus,
        settableStatuses: [PermissionStatus],
        nativeIdentifiers: [String],
        impacts: [PermissionStatus: PermissionChangeImpact] = [:],
        note: String? = nil,
    ) {
        self.kind = kind
        label = kind.label
        self.status = status
        self.settableStatuses = settableStatuses
        self.nativeIdentifiers = nativeIdentifiers.sorted()
        self.impacts = impacts
        self.note = note
    }
}

public struct AppPermissionsProviderPayload: Sendable {
    public let bundleID: String
    public let permissions: [AppPermission]
    public let note: String?

    public init(bundleID: String, permissions: [AppPermission], note: String? = nil) {
        self.bundleID = bundleID
        self.permissions = permissions.sorted { lhs, rhs in
            if lhs.label != rhs.label { return lhs.label < rhs.label }
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.nativeIdentifiers.lexicographicallyPrecedes(rhs.nativeIdentifiers)
        }
        self.note = note
    }
}

public struct AppPermissionsResult: Codable, Hashable, Sendable {
    public let deviceID: DeviceID
    public let sessionID: String
    public let generation: UInt64
    public let bundleID: String
    public let permissions: [AppPermission]
    public let note: String?

    public init(
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        bundleID: String,
        permissions: [AppPermission],
        note: String? = nil,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.bundleID = bundleID
        self.permissions = permissions
        self.note = note
    }
}

public struct PermissionMutationResult: Codable, Hashable, Sendable {
    public let permissions: AppPermissionsResult
    public let kind: PermissionKind?
    public let requestedStatus: PermissionStatus?

    public init(
        permissions: AppPermissionsResult,
        kind: PermissionKind?,
        requestedStatus: PermissionStatus?,
    ) {
        self.permissions = permissions
        self.kind = kind
        self.requestedStatus = requestedStatus
    }
}

public enum PermissionContract {
    public static func validate(bundleID: String) throws {
        guard !bundleID.isEmpty,
              bundleID.utf8.count <= 255,
              bundleID.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 45, 46, 48 ... 57, 65 ... 90, 95, 97 ... 122: true
                  default: false
                  }
              })
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Bundle identifier may contain only letters, digits, dot, hyphen, and underscore.",
                details: [.init(key: "field", value: "bundleId")],
            )
        }
    }
}
