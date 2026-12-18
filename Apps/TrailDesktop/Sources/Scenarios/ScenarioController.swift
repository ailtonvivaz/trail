import CryptoKit
import Foundation
import Observation
import TrailAppUI
import TrailClient

/// One step as the window shows it: what the file says, and how it went once it ran.
struct ScenarioStepItem: Identifiable {
    let id: Int
    let title: String?
    let wording: ScenarioStepWording
    let source: String?
    let line: Int?
    /// nil before a Run.
    let run: TrailScenarioRun.Step?

    var verdict: String { run?.verdict ?? "pending" }
}

/// An open Scenario: a file, checked again whenever it changes, with the device and the values it runs
/// with; or only a Run another client started, whose file this Mac's person never opened.
@MainActor
@Observable
final class ScenarioController {
    /// What the app knows of the Scenario's app on a device.
    enum DeviceFit: CaseIterable {
        case hasApp, noApp, unknown, off
    }

    /// Turn On, asked from this window: on its way, or why the device did not come up.
    enum PowerOn: Hashable {
        case idle, starting
        case failed(PresentationError)
    }

    let url: URL?
    private(set) var validation: TrailScenarioValidation?
    private(set) var failure: PresentationError?
    /// The Run the window shows: this file's, or the one it was opened for.
    private(set) var run: TrailScenarioRun?
    /// Another Scenario holds the chosen device.
    private(set) var otherRun: TrailScenarioRun?
    private(set) var isStarting = false
    private(set) var isStopping = false
    /// The app IDs each device's `applications` topic last said; none while unknown.
    private(set) var installed: [String: Set<String>] = [:]
    /// Devices whose apps another Trail on this Mac kept from being read: it holds them.
    private(set) var heldElsewhere: Set<String> = []
    private(set) var powerOn = PowerOn.idle
    /// The Scenario's app, once the chosen device has it.
    private(set) var appIcon: DesktopApplicationIcon?
    private(set) var deviceID: String?
    /// What the person typed, by variable.
    var values: [String: String] = [:]
    /// The Run waiting for the person's yes to erase app data.
    var pendingErase: PendingRun?
    /// Run or Stop did not take: said in the window, above where it is asked again.
    private(set) var actionError: PresentationError?

    /// Set by its window: a Run the person asked for here started on this device.
    @ObservationIgnored var started: (String) -> Void = { _ in }
    @ObservationIgnored private let state: DesktopAppState
    @ObservationIgnored private var source = ""
    @ObservationIgnored private var digest: String?
    @ObservationIgnored private var watcher: ScenarioFileWatcher?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    /// One `applications` subscription per device whose apps can be read.
    @ObservationIgnored private var watching: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var iconTask: Task<Void, Never>?
    @ObservationIgnored private var iconKey: String?
    @ObservationIgnored private let icons = ApplicationIconCache()
    /// The person picked the device: nothing moves it afterwards.
    @ObservationIgnored private var choseDevice = false

    private var service: any DesktopServicing { state.service }

    init(url: URL, state: DesktopAppState, deviceID: String? = nil) {
        self.url = url
        self.state = state
        choseDevice = deviceID != nil
        self.deviceID = deviceID
        watcher = ScenarioFileWatcher(url: url) { [weak self] in self?.read() }
        read()
    }

    init(run: TrailScenarioRun, state: DesktopAppState) {
        url = nil
        self.state = state
        self.run = run
        deviceID = run.device.id
        choseDevice = true
        follow()
    }

    func close() {
        watcher?.stop()
        for task in [reading, following, iconTask] + Array(watching.values) { task?.cancel() }
        watching = [:]
    }

    // MARK: What it shows

    var summary: TrailScenarioSummary? { validation?.summary }
    var diagnostics: [TrailScenarioDiagnostic] { validation?.diagnostics ?? [] }
    var appID: String? { summary?.app ?? run?.app }
    /// The Scenario's name; a file with errors has none to read, so its own.
    var title: String {
        if let name = run?.scenario.name, isRunning || url == nil { return name }
        return summary?.name ?? url?.lastPathComponent ?? ""
    }

    var isRunning: Bool { run.map { !$0.isFinished } ?? false }

    /// While it runs, and until the file changes after, the Run's own steps: what is on disk may already differ.
    var steps: [ScenarioStepItem] {
        if let run {
            return run.steps.map { step in
                ScenarioStepItem(
                    id: step.index, title: step.title, wording: ScenarioStepWording(step),
                    source: step.source, line: step.line, run: step
                )
            }
        }
        return (summary?.stepCalls ?? []).map { call in
            ScenarioStepItem(
                id: call.index, title: call.title, wording: ScenarioStepWording(call),
                source: call.source, line: call.line, run: nil
            )
        }
    }

    /// The step the list keeps in view.
    var currentStep: Int? {
        run?.steps.first { $0.verdict == "running" || $0.verdict == "failed" }?.index
    }

    var variables: [TrailScenarioVariable] { url == nil ? [] : summary?.variables ?? [] }

    /// The value a variable runs with: what the person typed, else the file's default.
    func value(of variable: TrailScenarioVariable) -> String? {
        if let typed = values[variable.name], !typed.isEmpty { return typed }
        return variable.defaultValue
    }

    // MARK: Devices

    var device: DesktopDevice? { state.devices.first { $0.id == deviceID } }

    /// The devices the Scenario can run on: its platform's, or every one.
    var devices: [DesktopDevice] {
        let platform = summary?.platform
        return state.devices.filter { device in
            device.id == deviceID || platform == nil || platform == (device.platform == .android ? "android" : "ios")
        }
    }

    /// Another Trail on this Mac holds the device: the daemon says so, or it refused to read its apps
    /// for that reason.
    func isHeldByOtherTrail(_ device: DesktopDevice) -> Bool {
        device.holder != nil || heldElsewhere.contains(device.id)
    }

    func fit(of device: DesktopDevice) -> DeviceFit {
        guard device.isStarted else { return .off }
        guard let appID, let apps = installed[device.id] else { return .unknown }
        return apps.contains(appID) ? .hasApp : .noApp
    }

    var deviceFit: DeviceFit? { device.map(fit) }

    /// What the devices' apps depend on: read again only when one of these changes.
    var devicesKey: [String] {
        devices.map { "\($0.id)|\($0.isStarted)|\(Self.reads($0))" } + [appID ?? ""]
    }

    func choose(_ id: String) {
        guard !isRunning, id != deviceID else { return }
        choseDevice = true
        select(id)
    }

    private func select(_ id: String?) {
        deviceID = id
        run = nil
        otherRun = nil
        powerOn = .idle
        actionError = nil
        follow()
        loadIcon()
    }

    /// Turn On: the window says it is starting, and why not if it does not. Once the device reports
    /// itself on, `refreshDevices` takes the notice away.
    func startDevice() {
        guard let deviceID, powerOn != .starting else { return }
        powerOn = .starting
        Task { [weak self, state] in
            let failure = await state.powerOn(deviceID)
            guard let self, self.deviceID == deviceID, let failure else { return }
            powerOn = .failed(failure)
        }
    }

    /// Reading a physical device's apps opens it: only one Trail already uses is asked.
    private static func reads(_ device: DesktopDevice) -> Bool {
        device.isStarted && (!device.isPhysical || device.usage?.state == .inUse)
    }

    /// Follows the apps of every device that can be read, so the window knows which have the app as
    /// it changes (installed, removed), and settles on one that does.
    func refreshDevices() {
        guard url != nil, appID != nil else { return }
        if deviceID == nil { select(initialDevice()) }
        if powerOn == .starting, device?.isStarted == true { powerOn = .idle }
        let readable = Set(devices.filter(Self.reads).map(\.id))
        for (id, task) in watching where !readable.contains(id) {
            task.cancel()
            watching[id] = nil
            installed[id] = nil
            heldElsewhere.remove(id)
        }
        for id in readable where watching[id] == nil { watching[id] = watch(id) }
        preferDeviceWithApp()
        loadIcon()
    }

    private func watch(_ id: String) -> Task<Void, Never> {
        Task { [weak self, service] in
            do {
                for try await observed in await service.observeApplications(deviceID: id) {
                    guard let self, !Task.isCancelled else { return }
                    switch observed {
                    case let .value(.success(inventory)):
                        installed[id] = Set(inventory.applications.map(\.id))
                        heldElsewhere.remove(id)
                        preferDeviceWithApp()
                        loadIcon()
                    case let .value(.failure(error)):
                        DesktopLog.runtime.debug("Scenario app not looked up code=\(error: error)")
                        installed[id] = nil
                        if PresentationError.map(error).technicalCode == TrailClientErrorCode.deviceInUse.rawValue {
                            heldElsewhere.insert(id)
                        } else {
                            heldElsewhere.remove(id)
                        }
                    case let .stale(error):
                        DesktopLog.runtime.debug("Scenario app list stale code=\(error: error)")
                    case .gap:
                        DesktopLog.runtime.debug("Scenario app list reported a gap; the next value replaces it")
                    case .current:
                        DesktopLog.runtime.debug("Scenario app list current after reconnect")
                    }
                }
            } catch is CancellationError {
                DesktopLog.runtime.debug("Scenario app list follow cancelled")
            } catch {
                DesktopLog.runtime.debug("Scenario app list follow ended code=\(error: error)")
            }
            // Ended: the next change of the devices follows it again.
            guard !Task.isCancelled else { return }
            self?.watching[id] = nil
        }
    }

    /// The app's icon on the chosen device, once it has the app.
    private func loadIcon() {
        guard let device, let appID, fit(of: device) == .hasApp else {
            iconTask?.cancel()
            iconKey = nil
            appIcon = nil
            return
        }
        let key = "\(device.id)|\(appID)"
        guard key != iconKey else { return }
        iconKey = key
        appIcon = nil
        iconTask?.cancel()
        let deviceID = device.id
        iconTask = Task { [weak self, service, icons] in
            do {
                let icon = try await icons.icon(deviceID: deviceID, applicationID: appID) { request in
                    try await service.applicationIcon(
                        deviceID: request.deviceID,
                        applicationID: request.applicationID,
                        revisionHint: request.revisionHint
                    )
                }
                guard let self, self.iconKey == key else { return }
                appIcon = icon
            } catch is CancellationError {
                DesktopLog.runtime.debug("Scenario app icon load cancelled")
            } catch {
                DesktopLog.runtime.debug("Scenario app icon not loaded code=\(error: error)")
            }
        }
    }

    private func initialDevice() -> String? {
        let devices = devices
        if let selected = devices.first(where: { $0.id == state.selectedDeviceID && $0.isStarted }) { return selected.id }
        return (devices.first(where: \.isStarted) ?? devices.first)?.id
    }

    private func preferDeviceWithApp() {
        guard !choseDevice, !isRunning, !isStarting, deviceFit == .noApp || deviceFit == .off,
              let better = devices.first(where: { fit(of: $0) == .hasApp })
        else { return }
        select(better.id)
    }

    // MARK: The file

    private func read() {
        guard let url else { return }
        reading?.cancel()
        reading = Task { [weak self, service] in
            do {
                let text = try await Task.detached { try String(contentsOf: url, encoding: .utf8) }.value
                let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
                guard self?.digest != digest || self?.failure != nil else { return }
                let validation = try await service.validateScenario(source: text, fileName: url.lastPathComponent)
                guard let self, !Task.isCancelled else { return }
                source = text
                self.digest = digest
                self.validation = validation
                failure = nil
                // The last result was of another text.
                if let run, run.isFinished, run.scenario.sha256 != digest { self.run = nil }
                refreshDevices()
                if following == nil { follow() }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                DesktopLog.runtime.error("Scenario file not read code=\(error: error)")
                failure = error is TrailClientError
                    ? PresentationError.map(error)
                    : PresentationError(
                        kind: .unexpected,
                        localizationKey: "scenario.error.unreadable",
                        technicalCode: String(reflecting: type(of: error)),
                        retryable: true
                    )
            }
        }
    }

    /// Reads the file again after a failure (the daemon was not up, the file was not there).
    func retry() { read() }

    // MARK: The Run

    var canRun: Bool {
        url != nil && validation?.valid == true && !isRunning && !isStarting && blocker == nil
    }

    /// Why Run is off, for its help tag: the window says it where it is fixed. A device whose apps
    /// cannot be read runs; only one known to lack the app is refused.
    var blocker: LocalizedStringResource? {
        if let device, otherRun != nil { return "scenario.blocked.busy \(device.name)" }
        if let missing = variables.first(where: { $0.required && (values[$0.name] ?? "").isEmpty }) {
            return "scenario.blocked.variable \(missing.name)"
        }
        guard let device else { return "scenario.blocked.no_device" }
        if !device.isStarted { return "scenario.blocked.off \(device.name)" }
        if isHeldByOtherTrail(device) { return "scenario.blocked.other_trail \(device.name)" }
        if deviceFit == .noApp { return "scenario.blocked.no_app \(device.name)" }
        return nil
    }

    /// What one Run is made of, taken when it was asked for: what the person confirms is what runs,
    /// even if the file, the values or the device change under the question.
    struct PendingRun {
        let deviceID: String
        let deviceName: String
        let source: String
        let fileName: String
        let environment: [String: String]
        let erasesDataFor: [String]
    }

    func requestRun() {
        guard let url, canRun, let device else { return }
        let pending = PendingRun(
            deviceID: device.id,
            deviceName: device.name,
            source: source,
            fileName: url.lastPathComponent,
            environment: values.filter { name, value in
                !value.isEmpty && variables.contains { $0.name == name }
            },
            erasesDataFor: summary?.erasesDataFor ?? []
        )
        // A physical device's data cannot come back: asked before the Run starts.
        if device.isPhysical, !pending.erasesDataFor.isEmpty {
            pendingErase = pending
        } else {
            start(pending, confirmed: false)
        }
    }

    /// The person's yes to `pending`, as the question described it.
    func confirmErase(_ pending: PendingRun) {
        pendingErase = nil
        guard !isRunning, !isStarting else { return }
        if deviceID != pending.deviceID { select(pending.deviceID) }
        start(pending, confirmed: true)
    }

    private func start(_ pending: PendingRun, confirmed: Bool) {
        isStarting = true
        actionError = nil
        Task { [weak self, service] in
            do {
                let result = try await DeviceEffectConfirmation.run(confirmed: confirmed) {
                    try await service.startScenarioRun(
                        deviceID: pending.deviceID,
                        source: pending.source,
                        fileName: pending.fileName,
                        environment: pending.environment
                    )
                }
                guard let self else { return }
                isStarting = false
                if let run = result.run, self.run?.id != run.id { self.run = run }
                started(pending.deviceID)
            } catch {
                guard let self else { return }
                isStarting = false
                if DeviceEffectConfirmation.effect(in: error) != nil, !confirmed {
                    pendingErase = pending
                    return
                }
                DesktopLog.runtime.error("Scenario not started code=\(error: error)")
                actionError = PresentationError.map(error)
            }
        }
    }

    func stop() {
        guard isRunning, !isStopping, let deviceID else { return }
        isStopping = true
        Task { [weak self, service] in
            do {
                try await service.cancelScenarioRun(deviceID: deviceID)
            } catch {
                DesktopLog.runtime.error("Scenario not stopped code=\(error: error)")
                self?.actionError = PresentationError.map(error)
            }
            self?.isStopping = false
        }
    }

    /// Whether this window is the one for `run`: it started it, or its file is the one that runs.
    func shows(_ run: TrailScenarioRun) -> Bool {
        self.run?.id == run.id || (digest != nil && digest == run.scenario.sha256)
    }

    /// Puts another client's Run of this same file in the window.
    func adopt(_ run: TrailScenarioRun) {
        guard self.run?.id != run.id else { return }
        choseDevice = true
        deviceID = run.device.id
        self.run = run
        otherRun = nil
        follow()
    }

    private func follow() {
        following?.cancel()
        following = nil
        guard let deviceID else { return }
        following = Task { [weak self, service] in
            let stream = await service.observeScenarioRun(deviceID: deviceID)
            do {
                for try await element in stream {
                    guard case let .value(result) = element else { continue }
                    guard let self else { return }
                    observed(result.run)
                }
            } catch {
                DesktopLog.runtime.debug("Scenario observation ended code=\(error: error)")
            }
        }
    }

    private func observed(_ latest: TrailScenarioRun) {
        if run?.id == latest.id {
            run = latest
            return
        }
        // Not ours to show over a Run still going; a finished one from before the window opened is old news.
        if latest.isFinished {
            otherRun = nil
        } else if digest == latest.scenario.sha256, url != nil {
            run = latest
        } else {
            otherRun = latest
        }
    }
}
