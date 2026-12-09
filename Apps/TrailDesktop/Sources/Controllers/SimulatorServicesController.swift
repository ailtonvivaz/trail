import Foundation
import Observation
import TrailLogging
import TrailClient

/// One iOS Simulator's system services: one toggle per service (the wallpaper's carries its
/// picker gallery), all on or all off, and the offer to take Apple's widgets off the Home Screen.
///
/// No profiles: the person cannot know whether a profile breaks their app, so they choose service
/// by service, ordered by what the selected app most likely uses. Trail never turns a service on
/// by itself; every change here is the person's.
@MainActor
@Observable
final class SimulatorServicesController {
    private(set) var catalog: TrailSimulatorProfileCatalog?
    private(set) var profile: TrailSimulatorProfile?
    private(set) var isChanging = false
    /// The value a switch was moved to while the device applies it: the switch shows it at once,
    /// with a spinner beside it, until the daemon answers (then the profile is the truth again).
    private(set) var pendingSwitches: [String: Bool] = [:]
    var presentedError: PresentationError?

    private let deviceID: String
    private let service: any DesktopSimulatorServicesServicing
    /// The app being followed; a second follower (the device-off notice) keeps it.
    private(set) var applicationID: String?
    /// The app's declarations were read for `applicationID`.
    private var declarationsRead = false
    private static let log = TrailLogger(.desktop, "simulator-services")

    init(deviceID: String, service: any DesktopSimulatorServicesServicing) {
        self.deviceID = deviceID
        self.service = service
    }

    // MARK: - Reading

    var settings: TrailSimulatorProfileSettings? { profile?.settings }

    var listedFeatures: [TrailSimulatorFeature] { catalog?.listedFeatures ?? [] }

    /// What the selected app's bundle declares, by feature.
    var declaredEvidence: [String: String] {
        guard let application = profile?.application, application.bundleID == applicationID else { return [:] }
        return Dictionary(application.features.map { ($0.feature, $0.evidence) }, uniquingKeysWith: { first, _ in first })
    }

    struct Section: Identifiable {
        /// `nil` without an app: every app-facing service in one section.
        let use: TrailSimulatorFeatureUse?
        let features: [TrailSimulatorFeature]

        var id: String { use?.rawValue ?? "all" }
    }

    /// Sections in the order the inspector shows them: what the app uses, may use, does not use,
    /// then the device's own.
    var sections: [Section] {
        let features = listedFeatures
        guard profile?.application != nil, applicationID != nil else {
            return [
                Section(use: nil, features: features.filter { !$0.isDeviceFeature }),
                Section(use: .device, features: features.filter(\.isDeviceFeature)),
            ].filter { !$0.features.isEmpty }
        }
        let declared = Set(declaredEvidence.keys)
        return TrailSimulatorFeatureUse.allCases.compactMap { use in
            let inSection = features.filter { TrailSimulatorFeatureUse.of($0, declared: declared) == use }
            return inSection.isEmpty ? nil : Section(use: use, features: inSection)
        }
    }

    func isOn(_ feature: TrailSimulatorFeature) -> Bool {
        settings?.isOn(feature) ?? true
    }

    var offCount: Int { listedFeatures.filter { !isOn($0) }.count }

    /// The device-off notice's one switch: every listed service off.
    var everythingOff: Bool { !listedFeatures.isEmpty && offCount == listedFeatures.count }

    var homeLayout: TrailSimulatorHomeLayout? { profile?.homeLayout }

    var state: TrailSimulatorProfileState? { profile?.state }

    func enablement(of feature: TrailSimulatorFeature) -> TrailSimulatorFeatureEnablement? {
        state?.liveEnabledFeatures.first { $0.feature == feature.id }
    }

    func notice(for feature: TrailSimulatorFeature) -> TrailSimulatorFeatureNotice? {
        profile?.notices.first { $0.feature == feature.id }
    }

    // MARK: - Following

    /// Follows the device's services until the caller's task ends (the daemon's
    /// `simulatorServices` observation): the first reading opens the screen and every change
    /// made elsewhere (the CLI, an agent) replaces it. Called again with another app it is a
    /// re-subscription, not a reload. The catalog and what the app declares are one-shot reads
    /// that wait for a reading and try again with the next one if they failed. A reading never
    /// lands while a change of this inspector is pending: its answer is the truth until then.
    func follow(applicationID: String?) async {
        if applicationID != self.applicationID {
            self.applicationID = applicationID
            declarationsRead = false
            if let profile, profile.application != nil { self.profile = withApplication(nil, of: profile) }
        }
        let observation = await service.observeSimulatorServices(deviceID: deviceID)
        do {
            for try await observed in observation {
                switch observed {
                case let .value(.success(current)):
                    await adopt(current, applicationID: applicationID)
                case let .value(.failure(error)):
                    Self.log.debug("Following the services failed; the next reading may recover. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
                case let .stale(error):
                    Self.log.debug("Following the services lost the daemon; the client reconnects. device=\(self.deviceID, privacy: .id) code=\(error: error)")
                case .current, .gap:
                    break
                }
            }
        } catch {
            Self.log.debug("Following the services ended. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
        }
    }

    private func adopt(_ current: TrailSimulatorProfile, applicationID: String?) async {
        guard !isChanging, applicationID == self.applicationID else { return }
        let next = withApplication(profile?.application, of: current)
        if next != profile { profile = next }
        if catalog == nil {
            do {
                catalog = try await service.simulatorServicesCatalog()
            } catch {
                Self.log.debug("Reading the services catalog failed; the next reading retries. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
            }
        }
        guard let applicationID, !declarationsRead else { return }
        do {
            let declared = try await service.simulatorServices(deviceID: deviceID, applicationID: applicationID).application
            guard applicationID == self.applicationID, let profile else { return }
            declarationsRead = true
            self.profile = withApplication(declared, of: profile)
        } catch {
            // An app Trail cannot read must not hide the device's own services.
            Self.log.debug("Reading the app's declarations failed; showing the services without them. device=\(self.deviceID, privacy: .id) cause=\(error: error)")
        }
    }

    private func withApplication(
        _ application: TrailSimulatorApplicationFeatures?,
        of profile: TrailSimulatorProfile
    ) -> TrailSimulatorProfile {
        TrailSimulatorProfile(
            slimEnabled: profile.slimEnabled,
            deviceID: profile.deviceID,
            settings: profile.settings,
            state: profile.state,
            notices: profile.notices,
            homeLayout: profile.homeLayout,
            application: application
        )
    }

    // MARK: - Changing, always because the person asked

    func setFeature(_ feature: TrailSimulatorFeature, on: Bool) {
        apply(
            on ? .enableFeature(feature.id, reason: "user") : .disableFeature(feature.id, reason: "user"),
            pending: [feature.id: on]
        )
    }

    /// Every switch moves at once, each with its spinner, until the device answers.
    func setAll(on: Bool) {
        apply(
            .setAll(enabled: on, reason: "user"),
            pending: Dictionary(uniqueKeysWithValues: listedFeatures.map { ($0.id, on) })
        )
    }


    func removeAppleWidgets() { apply(.clearAppleWidgets) }

    func restoreAppleWidgets() { apply(.restoreHomeLayout) }

    func cancelHomeChange() { apply(.cancelHomeLayoutChange) }

    private func apply(_ change: TrailSimulatorProfileChange, pending: [String: Bool] = [:]) {
        guard !isChanging else { return }
        isChanging = true
        pendingSwitches = pending
        Task {
            defer {
                isChanging = false
                pendingSwitches = [:]
            }
            do {
                let changed = try await service.changeSimulatorServices(change, deviceID: deviceID)
                // A change answers without the app's declarations; keep the ones already read.
                profile = withApplication(profile?.application, of: changed)
            } catch {
                presentedError = PresentationError.map(error)
            }
        }
    }
}
