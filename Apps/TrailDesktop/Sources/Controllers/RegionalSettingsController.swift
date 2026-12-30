import Foundation
import Observation
import TrailClient
import TrailLogging

/// The two sections of the Info that change the device's regional settings; each applies on its
/// own.
enum RegionalScope: Hashable, Sendable, CaseIterable {
    case language
    case time
}

/// What the Info shows for language, region, time zone and time: the values a section edits.
struct RegionalDraft: Equatable, Sendable {
    /// First preferred language, BCP 47.
    var language: String
    /// ISO 3166-1; iOS only (Android takes the language's).
    var region: String?
    /// nil: automatic.
    var timeZone: String?
    var timeMode: RegionalTimeMode
    var date: Date

    init(_ settings: RegionalSettings, now: Date) {
        language = settings.languages.first ?? "en"
        region = settings.region
        timeZone = switch settings.timeZone {
        case .automatic: nil
        case .identifier(let identifier): identifier
        }
        timeMode = settings.clock.mode
        date = settings.clock.customTime ?? now
    }
}

/// Language, region, time zone and time of one device in the Info.
///
/// `applied` is what the device has; `draft` is what the screen shows. Nothing applies on pick:
/// a section's Apply sends only that section, as one change set. Its effect (home screen restart,
/// app reopening) is read at once from the effect tables the daemon exports in the capabilities;
/// this side only intersects the changed fields with them, the platform rules stay in the core.
@MainActor
@Observable
final class RegionalSettingsController {
    enum Phase: Equatable {
        case idle
        case applying(restartsHomeScreen: Bool)
        case applied
        case failed
    }

    private(set) var applied: RegionalSettings?
    var draft: RegionalDraft?
    private(set) var phases: [RegionalScope: Phase] = [:]
    /// When `applied` was read: the device's custom time keeps moving after it.
    private var readAt: Date?
    var presentedError: PresentationError?

    private let deviceID: String
    private let service: any DesktopRegionalServicing
    private let now: @Sendable () -> Date
    private static let log = TrailLogger(.desktop, "regional")

    init(deviceID: String, service: any DesktopRegionalServicing, now: @escaping @Sendable () -> Date = Date.init) {
        self.deviceID = deviceID
        self.service = service
        self.now = now
    }

    var capabilities: RegionalCapabilities? { applied?.capabilities }

    /// What applying each section with something pending would do (nil: nothing pending).
    var effects: [RegionalScope: RegionalEffect] {
        var result: [RegionalScope: RegionalEffect] = [:]
        for scope in RegionalScope.allCases {
            result[scope] = effect(scope)
        }
        return result
    }

    var isAndroid: Bool {
        switch capabilities?.platform {
        case .androidEmulator, .androidDevice, .androidInstance: true
        case .iOSSimulator, .iOSDevice, .iOSInstance, nil: false
        }
    }

    // MARK: - Reading

    /// A reading of the device from the `regional` topic. A section with nothing pending follows
    /// what it reads; one with an edit keeps the edit.
    func observed(_ reading: Result<RegionalSettings, any Error>) {
        switch reading {
        case .success(let settings):
            adopt(settings)
        case .failure(let error):
            // A device without the capability or a failed read leaves the sections out; nothing to
            // apply means nothing to alert about.
            Self.log.debug("Reading the regional settings failed; sections hidden. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
            applied = nil
            draft = nil
        }
    }

    private func adopt(_ settings: RegionalSettings) {
        let fresh = RegionalDraft(settings, now: now())
        readAt = now()
        guard var current = draft else {
            applied = settings
            draft = fresh
            return
        }
        let pendingLanguage = hasPending(.language)
        let pendingTime = hasPending(.time)
        applied = settings
        if !pendingLanguage {
            current.language = fresh.language
            current.region = fresh.region
        }
        if !pendingTime {
            current.timeZone = fresh.timeZone
            current.timeMode = fresh.timeMode
            current.date = fresh.date
        }
        draft = current
    }

    // MARK: - What changes

    private var appliedDraft: RegionalDraft? { applied.map { RegionalDraft($0, now: now()) } }

    func languageChanged(_ field: KeyPath<RegionalDraft, String>) -> Bool {
        guard let draft, let appliedDraft else { return false }
        return draft[keyPath: field] != appliedDraft[keyPath: field]
    }

    var regionChanged: Bool {
        guard let draft, let appliedDraft, capabilities?.regionIsIndependent == true else { return false }
        return draft.region != appliedDraft.region
    }

    var timeZoneChanged: Bool {
        guard let draft, let appliedDraft else { return false }
        return draft.timeZone != appliedDraft.timeZone
    }

    /// The mode, or the custom time of a custom mode. The applied status bar time moves with the
    /// Mac's clock, so only the mode or a date the person picked counts.
    var timeChanged: Bool {
        guard let draft, let applied else { return false }
        if draft.timeMode != applied.clock.mode { return true }
        return draft.timeMode.usesCustomTime && datePicked
    }

    /// The person moved the date picker since the time section last matched the device.
    private var datePicked = false

    /// The date the picker shows at `date`. Until the person picks one it follows the device: the
    /// applied custom time plus what passed since it was read (the Android clock and the iOS
    /// status bar keep moving), or the Mac's time when the device is on automatic.
    func displayedDate(at date: Date) -> Date {
        guard let draft else { return date }
        if datePicked { return draft.date }
        if let custom = applied?.clock.customTime, let readAt {
            return custom.addingTimeInterval(date.timeIntervalSince(readAt))
        }
        return date
    }

    func hasPending(_ scope: RegionalScope) -> Bool {
        switch scope {
        case .language: languageChanged(\.language) || regionChanged
        case .time: timeZoneChanged || timeChanged
        }
    }

    /// The change set of one section: only what differs.
    func changes(_ scope: RegionalScope) -> RegionalChanges {
        guard let draft, let applied else { return RegionalChanges() }
        switch scope {
        case .language:
            var changes = RegionalChanges()
            if languageChanged(\.language) {
                // Applying a language replaces the device's list with it.
                changes.languages = [draft.language]
            }
            if regionChanged { changes.region = draft.region }
            return changes
        case .time:
            var changes = RegionalChanges()
            if timeZoneChanged {
                changes.timeZone = draft.timeZone.map(RegionalTimeZone.identifier) ?? .automatic
            }
            if timeChanged {
                changes.clock = draft.timeMode.usesCustomTime
                    ? RegionalClock(mode: draft.timeMode, customTime: displayedDate(at: now()))
                    : .automatic
            }
            return changes
        }
    }

    /// The changed fields of one section against the daemon's effect tables: set intersection only.
    private func effect(_ scope: RegionalScope) -> RegionalEffect? {
        guard hasPending(scope), let applied else { return nil }
        var fields: Set<RegionalField> = []
        switch scope {
        case .language:
            if languageChanged(\.language) { fields.insert(.languages) }
            if regionChanged { fields.insert(.region) }
        case .time:
            if timeZoneChanged { fields.insert(.timeZone) }
            if timeChanged, draft?.timeMode == .application || applied.clock.mode == .application {
                fields.insert(.applicationTime)
            }
        }
        let capabilities = applied.capabilities
        return RegionalEffect(
            restartsHomeScreen: fields.contains { capabilities.homeScreenRestartFields.contains($0) },
            relaunchesApplication: fields.contains { capabilities.applicationRelaunchFields.contains($0) }
        )
    }

    func phase(_ scope: RegionalScope) -> Phase { phases[scope] ?? .idle }

    var isApplying: Bool {
        phases.values.contains { if case .applying = $0 { true } else { false } }
    }

    /// The person moved the date picker: it now counts as their custom time.
    func pickDate(_ date: Date) {
        datePicked = true
        draft?.date = date
    }

    func setTimeMode(_ mode: RegionalTimeMode) {
        guard var current = draft else { return }
        if mode.usesCustomTime, !current.timeMode.usesCustomTime {
            current.date = now()
        }
        current.timeMode = mode
        draft = current
    }

    // MARK: - Changing, only because the person asked

    func discard(_ scope: RegionalScope) {
        guard var current = draft, let appliedDraft else { return }
        switch scope {
        case .language:
            current.language = appliedDraft.language
            current.region = appliedDraft.region
        case .time:
            current.timeZone = appliedDraft.timeZone
            current.timeMode = appliedDraft.timeMode
            current.date = appliedDraft.date
            datePicked = false
        }
        draft = current
        phases[scope] = nil
    }

    /// Applies only `scope`. `relaunchArguments` are what the app under test reopens with.
    func apply(_ scope: RegionalScope, relaunchArguments: [String]) {
        let changes = changes(scope)
        guard !changes.isEmpty, !isApplying else { return }
        phases[scope] = .applying(restartsHomeScreen: effect(scope)?.restartsHomeScreen ?? false)
        Task {
            do {
                let result = try await service.applyRegionalChanges(
                    deviceID: deviceID,
                    changes: changes,
                    relaunchArguments: relaunchArguments
                )
                // The section's edit is now the device's: sync it to what the device reads back.
                discardAfterApply(scope, settings: result.settings)
                phases[scope] = .applied
                try? await Task.sleep(for: .seconds(3))
                if phases[scope] == .applied { phases[scope] = nil }
            } catch {
                Self.log.debug("Applying a regional change failed. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
                phases[scope] = .failed
                presentedError = PresentationError.map(error)
            }
        }
    }

    private func discardAfterApply(_ scope: RegionalScope, settings: RegionalSettings) {
        applied = settings
        readAt = now()
        discard(scope)
    }
}
