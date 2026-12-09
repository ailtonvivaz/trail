import Foundation

struct DesktopDeepLinksTarget: Hashable, Sendable {
    let deviceID: String
    let applicationID: String
}

struct DesktopSavedDeepLink: Identifiable, Hashable, Sendable {
    let id: String
    let applicationID: String
    let name: String
    let url: URL
    let createdAt: Date
}

struct DesktopDeepLinkCollection: Hashable, Sendable {
    let applicationID: String
    /// Authoritative newest-first order.
    let links: [DesktopSavedDeepLink]
}

struct DesktopDeepLinksCapability: Hashable, Sendable {
    let list: DesktopToolOperationAvailability
    let save: DesktopToolOperationAvailability
    let delete: DesktopToolOperationAvailability
    let openURL: DesktopToolOperationAvailability

    var hasUsableOperation: Bool {
        // Delete depends on a listed item in this UI, so it cannot make the tool useful alone.
        [list, save, openURL].contains { $0.status != .unavailable }
    }

    var isDegraded: Bool {
        [list, save, delete, openURL].contains { $0.status == .degraded }
    }
}

enum DeepLinksPresentationState: Hashable, Sendable {
    case inactive
    case requiresDevice
    case requiresApplication
    case loading
    case ready
    case unavailable(PresentationError)
    case stale(PresentationError)
    case cancelled
    case failed(PresentationError)
}

enum DeepLinksLibraryState: Hashable, Sendable {
    case idle
    case loading
    case ready
    case empty
    case unavailable(PresentationError)
    case stale(PresentationError)
    case cancelled
    case failed(PresentationError)
}

enum DeepLinksMutation: Hashable, Sendable {
    case save
    case delete(id: String)
    case open(url: URL)
}

enum DeepLinksActionState: Hashable, Sendable {
    case idle
    case running(DeepLinksMutation)
    case succeeded(DeepLinksMutation)
    case stale(PresentationError)
    case cancelled
    case failed(PresentationError)
}

enum DesktopDeepLinksServiceError: Error, Hashable, Sendable {
    case invalidResponse(String)
    case staleTarget(String)

    var technicalCode: String {
        switch self {
        case let .invalidResponse(code), let .staleTarget(code): code
        }
    }
}
