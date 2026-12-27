import Foundation

enum DesktopPermissionKind: String, CaseIterable, Hashable, Sendable {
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

    var title: LocalizedStringResource {
        switch self {
        case .location: "permissions.kind.location"
        case .camera: "permissions.kind.camera"
        case .microphone: "permissions.kind.microphone"
        case .photos: "permissions.kind.photos"
        case .contacts: "permissions.kind.contacts"
        case .calendar: "permissions.kind.calendar"
        case .reminders: "permissions.kind.reminders"
        case .motion: "permissions.kind.motion"
        case .mediaLibrary: "permissions.kind.media_library"
        case .siri: "permissions.kind.siri"
        case .notifications: "permissions.kind.notifications"
        case .tracking: "permissions.kind.tracking"
        case .bluetooth: "permissions.kind.bluetooth"
        case .speechRecognition: "permissions.kind.speech_recognition"
        case .faceID: "permissions.kind.face_id"
        case .health: "permissions.kind.health"
        case .localNetwork: "permissions.kind.local_network"
        case .phone: "permissions.kind.phone"
        case .sms: "permissions.kind.sms"
        case .storage: "permissions.kind.storage"
        case .sensors: "permissions.kind.sensors"
        case .nearbyDevices: "permissions.kind.nearby_devices"
        case .unknown: "permissions.kind.unknown"
        }
    }

    var symbolName: String {
        switch self {
        case .location: "trail.location"
        case .camera: "trail.camera"
        case .microphone: "trail.microphone"
        case .photos: "trail.captures"
        case .contacts: "person.crop.circle"
        case .calendar: "calendar"
        case .reminders: "checklist"
        case .motion, .sensors: "figure.walk.motion"
        case .mediaLibrary: "music.note.list"
        case .siri, .speechRecognition: "trail.audio"
        case .notifications: "bell"
        case .tracking: "trail.focus"
        case .bluetooth: "trail.cellular"
        case .faceID: "trail.face"
        case .health: "heart"
        case .localNetwork, .nearbyDevices: "trail.local-network"
        case .phone: "phone"
        case .sms: "message"
        case .storage: "externaldrive"
        case .unknown: "questionmark.circle"
        }
    }
}

enum DesktopPermissionStatus: String, CaseIterable, Hashable, Sendable {
    case notDetermined = "not_determined"
    case denied
    case granted
    case grantedWhileUsing = "granted_while_using"
    case grantedAlways = "granted_always"
    case grantedLimited = "granted_limited"
    case grantedApproximate = "granted_approximate"
    case mixed
    case unknown

    var title: LocalizedStringResource {
        switch self {
        case .notDetermined: "permissions.status.not_determined"
        case .denied: "permissions.status.denied"
        case .granted: "permissions.status.granted"
        case .grantedWhileUsing: "permissions.status.granted_while_using"
        case .grantedAlways: "permissions.status.granted_always"
        case .grantedLimited: "permissions.status.granted_limited"
        case .grantedApproximate: "permissions.status.granted_approximate"
        case .mixed: "permissions.status.mixed"
        case .unknown: "permissions.status.unknown"
        }
    }
}

enum DesktopPermissionImpact: Int, Hashable, Sendable, Comparable {
    case none = 0
    case appRestart = 1
    case springboardRestart = 2

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

struct DesktopPermissionsTarget: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
}

enum DesktopPermissionRowID: Hashable, Sendable {
    case canonical(DesktopPermissionKind)
    case unknown(nativeIdentifier: String)

    var stableValue: String {
        switch self {
        case let .canonical(kind): "canonical:\(kind.rawValue)"
        case let .unknown(nativeIdentifier): "unknown:\(nativeIdentifier)"
        }
    }
}

struct DesktopPermissionRow: Identifiable, Hashable, Sendable {
    let id: DesktopPermissionRowID
    let kind: DesktopPermissionKind
    let status: DesktopPermissionStatus
    let settableStatuses: [DesktopPermissionStatus]
    let nativeIdentifiers: [String]
    let impacts: [DesktopPermissionStatus: DesktopPermissionImpact]

    var isConfigurable: Bool { !settableStatuses.isEmpty }
}

struct DesktopPermissionsCatalog: Hashable, Sendable {
    let target: DesktopPermissionsTarget
    let sessionID: String
    let generation: UInt64
    let rows: [DesktopPermissionRow]
}

enum DesktopPermissionsOperationStatus: Hashable, Sendable {
    case ready
    case degraded
    case unavailable
}

struct DesktopPermissionsDiagnostic: Hashable, Sendable {
    let code: String
}

struct DesktopPermissionsOperationAvailability: Hashable, Sendable {
    let status: DesktopPermissionsOperationStatus
    let diagnostic: DesktopPermissionsDiagnostic?

    var isUsable: Bool { status != .unavailable }
}

struct DesktopPermissionsCapability: Hashable, Sendable {
    let list: DesktopPermissionsOperationAvailability
    let set: DesktopPermissionsOperationAvailability
    let reset: DesktopPermissionsOperationAvailability
}

struct DesktopPermissionMutation: Hashable, Sendable {
    let target: DesktopPermissionsTarget
    let rowID: DesktopPermissionRowID
    let kind: DesktopPermissionKind
    let requestedStatus: DesktopPermissionStatus
    let impact: DesktopPermissionImpact
}

enum DesktopPermissionIntent: Hashable, Sendable {
    case set(DesktopPermissionMutation)
    case reset(target: DesktopPermissionsTarget, impact: DesktopPermissionImpact)

    var target: DesktopPermissionsTarget {
        switch self {
        case let .set(mutation): mutation.target
        case let .reset(target, _): target
        }
    }

    var impact: DesktopPermissionImpact {
        switch self {
        case let .set(mutation): mutation.impact
        case let .reset(_, impact): impact
        }
    }
}

enum DesktopPermissionReceiptKind: Hashable, Sendable {
    case set(rowID: DesktopPermissionRowID, status: DesktopPermissionStatus)
    case reset
}

struct DesktopPermissionReceipt: Hashable, Sendable {
    let target: DesktopPermissionsTarget
    let kind: DesktopPermissionReceiptKind
    let catalogGeneration: UInt64
    let impact: DesktopPermissionImpact
}

enum PermissionsPresentationState: Hashable, Sendable {
    case inactive
    case requiresApplication
    case loading
    case ready
    case empty
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum DesktopPermissionsServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)

    var technicalCode: String {
        switch self {
        case let .invalidResponse(code): code
        }
    }
}
