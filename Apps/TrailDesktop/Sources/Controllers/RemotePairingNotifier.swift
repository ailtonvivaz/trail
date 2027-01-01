import AppKit
import TrailClient
import TrailLogging
import UserNotifications

/// What the app-wide approver posts for pairing: the "paired" notice and the request to allow.
@MainActor
protocol RemotePairingNotifying: AnyObject {
    func notifyPaired(deviceName: String, clientID: String)
    /// Only a link can be acknowledged from a notification.
    func requestApproval(_ notice: RemotePairingApprovalNotice, shown: @escaping @MainActor () async -> Void)
    func withdrawApproval(requestID: String)
}

/// A nearby notice can lead to the request. It never receives the digits from the window.
struct RemotePairingApprovalNotice {
    let requestID: String
    let deviceName: String
    let linkCode: String?

    init(_ request: TrailRemotePairingRequest) {
        requestID = request.requestID
        deviceName = request.deviceName
        linkCode = request.kind == .link ? request.confirmationCode : nil
    }
}

/// Where a waiting pairing request shows, by whether Trail is the app in front. The approval window
/// always opens; the backup notice only when Trail is not in
/// front, where the person may not be looking at the window.
enum RemotePairingApprovalPresentation: Equatable {
    /// Trail is active: the window comes forward and takes focus.
    case bringForward
    /// Another app is in front: the window floats above the others without taking the keyboard
    /// focus, one Dock bounce calls attention, and the notice is posted too.
    case floatAbove

    init(trailIsActive: Bool) {
        self = trailIsActive ? .bringForward : .floatAbove
    }

    var postsNotice: Bool { self == .floatAbove }
}

/// The macOS notices of remote pairing.
///
/// - `remote.paired`: a device paired straight from the QR (no code step). Offers Forget; tapping
///   it opens Settings › Remote Access.
/// - `remote.approve`: a link request. Offers Allow and Refuse. Allow needs the Mac unlocked.
/// - `remote.nearby`: opens the approval window without disclosing the code or offering Allow.
///
/// Also the notification center's delegate, so the notices show while Trail is frontmost too.
@MainActor
final class RemotePairingNotifier: NSObject, UNUserNotificationCenterDelegate, RemotePairingNotifying {
    static let shared = RemotePairingNotifier()

    static let categoryID = "remote.paired"
    static let forgetActionID = "remote.paired.forget"
    static let approveCategoryID = "remote.approve"
    static let nearbyCategoryID = "remote.nearby"
    static let allowActionID = "remote.approve.allow"
    static let refuseActionID = "remote.approve.refuse"
    private nonisolated static let clientIDKey = "clientID"
    private nonisolated static let requestIDKey = "requestID"
    private nonisolated static let codeKey = "code"
    private static let log = TrailLogger(.desktop, "remote-pairing-notice")

    private var forget: (@MainActor (String) async -> Bool)?
    private var openRemoteAccess: (@MainActor () -> Void)?
    private var decide: (@MainActor (String, Bool, String?) async -> Void)?
    private var openApproval: (@MainActor (String, RemotePairingApprovalPresentation) async -> Void)?
    private var requestedAuthorization = false
    private var pendingApprovals: Set<String> = []

    /// Wires the notices to the app: `forget` revokes a client by id (`false` when nothing matched),
    /// `openRemoteAccess` brings Settings › Remote Access forward, `decide` answers a request by id
    /// with the code the notice showed, `openApproval` brings the approval window forward.
    func install(
        forget: @escaping @MainActor (String) async -> Bool,
        openRemoteAccess: @escaping @MainActor () -> Void,
        decide: @escaping @MainActor (String, Bool, String?) async -> Void,
        openApproval: @escaping @MainActor (String, RemotePairingApprovalPresentation) async -> Void
    ) {
        self.forget = forget
        self.openRemoteAccess = openRemoteAccess
        self.decide = decide
        self.openApproval = openApproval
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let forgetAction = UNNotificationAction(
            identifier: Self.forgetActionID,
            title: String(localized: "remote.revoke"),
            options: [.destructive]
        )
        let paired = UNNotificationCategory(identifier: Self.categoryID, actions: [forgetAction], intentIdentifiers: [])
        // Allow is never the default of the notice and needs the Mac unlocked: it grants access to the Mac.
        let allowAction = UNNotificationAction(
            identifier: Self.allowActionID,
            title: String(localized: "remote.allow"),
            options: [.authenticationRequired]
        )
        let refuseAction = UNNotificationAction(
            identifier: Self.refuseActionID,
            title: String(localized: "remote.refuse"),
            options: []
        )
        let approve = UNNotificationCategory(
            identifier: Self.approveCategoryID,
            actions: [allowAction, refuseAction],
            intentIdentifiers: []
        )
        let nearby = UNNotificationCategory(identifier: Self.nearbyCategoryID, actions: [], intentIdentifiers: [])
        center.setNotificationCategories([paired, approve, nearby])
    }

    /// Posts the "paired" notice for a device that just paired. Asks for authorization the first time.
    func notifyPaired(deviceName: String, clientID: String) {
        Task {
            let content = UNMutableNotificationContent()
            content.title = String(localized: "remote.paired.title \(deviceName)")
            content.body = String(localized: "remote.paired.body")
            content.sound = .default
            content.categoryIdentifier = Self.categoryID
            content.userInfo = [Self.clientIDKey: clientID]
            await post(content, identifier: "remote.paired.\(clientID)")
        }
    }

    /// A nearby notice has no code in its text, actions or metadata.
    static func approvalContent(_ notice: RemotePairingApprovalNotice) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "remote.approve.title \(notice.deviceName)")
        content.sound = .default
        if let code = notice.linkCode {
            content.body = String(localized: "remote.approve.body \(RemotePairingApprovalSheet.spaced(code))")
            content.categoryIdentifier = approveCategoryID
            content.userInfo = [requestIDKey: notice.requestID, codeKey: code]
        } else {
            content.body = String(localized: "remote.nearby_notice")
            content.categoryIdentifier = nearbyCategoryID
            content.userInfo = [requestIDKey: notice.requestID]
        }
        return content
    }

    func requestApproval(_ notice: RemotePairingApprovalNotice, shown: @escaping @MainActor () async -> Void) {
        let id = notice.requestID
        pendingApprovals.insert(id)
        Task {
            guard pendingApprovals.contains(id) else { return }
            let presentation = RemotePairingApprovalPresentation(trailIsActive: NSApp.isActive)
            await openApproval?(id, presentation)
            guard presentation.postsNotice, pendingApprovals.contains(id) else { return }
            let posted = await post(
                Self.approvalContent(notice), identifier: Self.approvalIdentifier(id),
                canRequestAuthorization: notice.linkCode != nil
            )
            guard pendingApprovals.contains(id) else {
                withdrawApproval(requestID: id)
                return
            }
            if posted, notice.linkCode != nil { await shown() }
        }
    }

    /// Removes the notice of a request that ended (decided elsewhere, or expired).
    func withdrawApproval(requestID: String) {
        pendingApprovals.remove(requestID)
        let center = UNUserNotificationCenter.current()
        let identifier = Self.approvalIdentifier(requestID)
        center.removeDeliveredNotifications(withIdentifiers: [identifier])
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
    }

    private static func approvalIdentifier(_ requestID: String) -> String { "remote.approve.\(requestID)" }

    /// Posts a notice; `false` when it could not be shown (notifications not allowed, or the post failed).
    @discardableResult
    private func post(
        _ content: UNMutableNotificationContent, identifier: String, canRequestAuthorization: Bool = true
    ) async -> Bool {
        let center = UNUserNotificationCenter.current()
        if canRequestAuthorization, !requestedAuthorization {
            requestedAuthorization = true
            do {
                _ = try await center.requestAuthorization(options: [.alert, .sound])
            } catch {
                Self.log.debug("Notification authorization failed: \(error: error)")
            }
        }
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            Self.log.debug("Pairing notice skipped, notifications not allowed (status \(settings.authorizationStatus.rawValue, privacy: .private))")
            return false
        }
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        do {
            try await center.add(request)
            return true
        } catch {
            Self.log.debug("Pairing notice not posted: \(error: error)")
            return false
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let content = response.notification.request.content
        await handle(
            actionID: response.actionIdentifier,
            categoryID: content.categoryIdentifier,
            clientID: content.userInfo[Self.clientIDKey] as? String,
            requestID: content.userInfo[Self.requestIDKey] as? String,
            code: content.userInfo[Self.codeKey] as? String
        )
    }

    private func handle(actionID: String, categoryID: String, clientID: String?, requestID: String?, code: String?) async {
        switch actionID {
        case Self.forgetActionID:
            guard let clientID else { return }
            let matched = await forget?(clientID) ?? false
            if !matched { Self.log.debug("Forget from the pairing notice matched no client (\(clientID, privacy: .private))") }
        case Self.allowActionID, Self.refuseActionID:
            guard categoryID == Self.approveCategoryID, let requestID, let code else { return }
            await decide?(requestID, actionID == Self.allowActionID, code)
        case UNNotificationDefaultActionIdentifier:
            if categoryID == Self.approveCategoryID || categoryID == Self.nearbyCategoryID {
                guard let requestID else { return }
                await openApproval?(requestID, .bringForward)
            } else if let openRemoteAccess {
                openRemoteAccess()
            } else {
                Self.log.debug("Pairing notice tapped, nothing wired to open Remote Access")
            }
        default:
            break
        }
    }
}
