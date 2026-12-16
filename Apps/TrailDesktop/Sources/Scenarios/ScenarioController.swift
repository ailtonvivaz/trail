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

    let url: URL?
    private(set) var validation: TrailScenarioValidation?
    private(set) var failure: PresentationError?
    /// The Run the window shows: this file's, or the one it was opened for.
    private(set) var run: TrailScenarioRun?
    /// Another Scenario holds the chosen device.
    private(set) var otherRun: TrailScenarioRun?
    private(set) var isStarting = false
    private(set) var isStopping = false
    private(set) var fits: [String: DeviceFit] = [:]
    private(set) var deviceID: String?
    /// What the person typed, by variable.
    var values: [String: String] = [:]
    /// The Run waiting for the person's yes to erase app data.
    var pendingErase: PendingRun?
    var presentedError: PresentationError?

    /// Set by its window: a Run the person asked for here started on this device.
    @ObservationIgnored var started: (String) -> Void = { _ in }
    @ObservationIgnored private let state: DesktopAppState
    @ObservationIgnored private var source = ""
    @ObservationIgnored private var digest: String?
    @ObservationIgnored private var watcher: ScenarioFileWatcher?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var fitting: Task<Void, Never>?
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
        for task in [reading, following, fitting] { task?.cancel() }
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

    var missesValue: Bool {
        variables.contains { $0.required && (values[$0.name] ?? "").isEmpty }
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

    func fit(of device: DesktopDevice) -> DeviceFit {
        device.isStarted ? fits[device.id] ?? .unknown : .off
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
        follow()
    }

    func startDevice() {
        guard let deviceID else { return }
        state.startDevice(deviceID)
    }

    /// Reading a physical device's apps opens it: only one Trail already uses is asked.
    private static func reads(_ device: DesktopDevice) -> Bool {
        device.isStarted && (!device.isPhysical || device.usage?.state == .inUse)
    }

    /// Finds which devices have the app, one at a time, and settles on one that does.
    func refreshDevices() {
        guard url != nil, let appID else { return }
        if deviceID == nil { select(initialDevice()) }
        fitting?.cancel()
        let candidates = devices.filter(Self.reads)
        // The chosen one first: it is the one that says something in the window.
        let ordered = candidates.filter { $0.id == deviceID } + candidates.filter { $0.id != deviceID }
        fitting = Task { [weak self, service] in
            for device in ordered {
                let fit: DeviceFit
                do {
                    let inventory = try await service.applications(deviceID: device.id)
                    fit = inventory.applications.contains { $0.id == appID } ? .hasApp : .noApp
                } catch {
                    DesktopLog.runtime.debug("Scenario app not looked up code=\(error: error)")
                    fit = .unknown
                }
                guard let self, !Task.isCancelled else { return }
                fits[device.id] = fit
            }
            self?.preferDeviceWithApp()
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
        url != nil && validation?.valid == true && !isRunning && !isStarting && otherRun == nil
            && !missesValue && device?.isStarted == true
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
                presentedError = PresentationError.map(error)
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
                self?.presentedError = PresentationError.map(error)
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
