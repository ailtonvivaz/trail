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
        impacts: [PermissionStatus: PermissionChangeImpact],
        note: String? = nil,
    ) {
        self.kind = kind
        label = kind.label
        self.status = status
        self.settableStatuses = settableStatuses
        self.nativeIdentifiers = nativeIdentifiers
        self.impacts = impacts
        self.note = note
    }

    private struct EncodedImpact: Codable, Hashable {
        let status: PermissionStatus
        let impact: PermissionChangeImpact
    }

    private enum CodingKeys: String, CodingKey {
        case kind
        case label
        case status
        case settableStatuses
        case nativeIdentifiers
        case impacts
        case note
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(PermissionKind.self, forKey: .kind)
        label = try container.decode(String.self, forKey: .label)
        status = try container.decode(PermissionStatus.self, forKey: .status)
        settableStatuses = try container.decode([PermissionStatus].self, forKey: .settableStatuses)
        nativeIdentifiers = try container.decode([String].self, forKey: .nativeIdentifiers)
        let encodedImpacts = try container.decode([EncodedImpact].self, forKey: .impacts)
        var decodedImpacts: [PermissionStatus: PermissionChangeImpact] = [:]
        for impact in encodedImpacts {
            guard decodedImpacts.updateValue(impact.impact, forKey: impact.status) == nil else {
                throw DecodingError.dataCorruptedError(
                    forKey: .impacts,
                    in: container,
                    debugDescription: "Permission impacts must have unique statuses.",
                )
            }
        }
        impacts = decodedImpacts
        note = try container.decodeIfPresent(String.self, forKey: .note)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(kind, forKey: .kind)
        try container.encode(label, forKey: .label)
        try container.encode(status, forKey: .status)
        try container.encode(settableStatuses, forKey: .settableStatuses)
        try container.encode(nativeIdentifiers, forKey: .nativeIdentifiers)
        try container.encode(impacts.map { status, impact in
            EncodedImpact(status: status, impact: impact)
        }.sorted { $0.status.rawValue < $1.status.rawValue }, forKey: .impacts)
        try container.encodeIfPresent(note, forKey: .note)
    }
}

public struct AppPermissionsResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let bundleID: String
    public let permissions: [AppPermission]
    public let note: String?
    public let metadata: ResponseMetadata

    public init(
        deviceID: String,
        sessionID: String,
        generation: UInt64,
        bundleID: String,
        permissions: [AppPermission],
        note: String?,
        metadata: ResponseMetadata,
    ) {
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.generation = generation
        self.bundleID = bundleID
        self.permissions = permissions
        self.note = note
        self.metadata = metadata
    }
}

enum PermissionContract {
    static func validate(bundleID: String) throws {
        guard !bundleID.isEmpty,
              bundleID.utf8.count <= 255,
              bundleID.unicodeScalars.allSatisfy({ scalar in
                  switch scalar.value {
                  case 45, 46, 48 ... 57, 65 ... 90, 95, 97 ... 122: true
                  default: false
                  }
              })
        else {
            throw TrailClientError(
                code: .invalidArgument,
                message: "Bundle identifier may contain only letters, digits, dot, hyphen, and underscore.",
                details: [.init(key: "field", value: "bundleId")],
            )
        }
    }
}
