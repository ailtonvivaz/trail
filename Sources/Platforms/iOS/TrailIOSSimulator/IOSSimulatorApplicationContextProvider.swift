import Foundation
import TrailRuntime

actor IOSSimulatorApplicationContextProvider {
    private let udid: String
    private let xcrunPath: String
    private let commandExecutor: any SimulatorCommandExecuting
    private let clock: any RuntimeClock
    private let generation: UInt64
    /// Seconds since the guest booted; `nil` when unknown. Nothing before the boot can be the
    /// current foreground, so history is read from the boot on (`reconcile`).
    private let secondsSinceBoot: @Sendable () -> UInt64?
    private var sequence: UInt64 = 0
    private var visible = FrontBoardVisibleApplications()
    /// Which apps run, from the same FrontBoard record; complete once the history read covered the
    /// boot.
    private var running = FrontBoardRunningApplications()
    private var pendingHome: Task<Void, Never>?
    /// Counts live FrontBoard transitions, so a reconcile that raced one does not win.
    private var liveTransitionCount: UInt64 = 0
    private var liveSurface: ApplicationSurface?
    private var liveVisible: [String] = []

    init(
        udid: String,
        xcrunPath: String = "/usr/bin/xcrun",
        commandExecutor: any SimulatorCommandExecuting = SubprocessCommandExecutor(),
        clock: any RuntimeClock = ContinuousRuntimeClock(),
        generation: UInt64 = 1,
        secondsSinceBoot: (@Sendable () -> UInt64?)? = nil
    ) {
        self.secondsSinceBoot = secondsSinceBoot ?? {
            IOSSimulatorBootIdentityResolver.secondsSinceBoot(udid: udid)
        }
        self.udid = udid
        self.xcrunPath = xcrunPath
        self.commandExecutor = commandExecutor
        self.clock = clock
        self.generation = generation
    }

    func observe() throws -> ApplicationContextObservationStream {
        let process = IOSSimulatorLogStreamProcess(command: SimulatorCommand(
            executable: xcrunPath,
            arguments: [
                "simctl", "spawn", udid, "log", "stream", "--style", "compact",
                "--level", "debug", "--predicate",
                FrontBoardLineParser.logPredicate,
            ]
        ))
        return ApplicationContextObservationStream { continuation in
            // One consumer keeps log order: `Background A` after `Foreground B` must not be applied the other way round.
            let consumer = Task { [weak self] in
                var reason = "exit"
                do {
                    for try await line in process.lines {
                        guard let self else { return }
                        await self.consume(line, continuation: continuation)
                    }
                } catch {
                    reason = String(reflecting: type(of: error))
                }
                continuation.finish(throwing: TrailError(
                    code: .hostTransportUnavailable,
                    message: "The FrontBoard event stream ended.",
                    details: [.init(key: "reason", value: reason)]
                ))
            }
            continuation.onTermination = { @Sendable _ in
                process.stop()
                consumer.cancel()
            }
        }
    }

    /// An app left in front longer than the window reads as `unknown`. Measured on iOS 27.2:
    /// 2h costs ~1.4s against ~1.2s for 10m; 6h ~3s; the whole log ~11s. A guest whose log grew
    /// large (an iPhone Duo after many boots) took 9.4s for 2h, past the deadline, so the window
    /// also stops at the boot: the history before it cannot hold the current foreground.
    func reconcile() async throws -> ApplicationContextObservation {
        let transitionsBefore = liveTransitionCount
        // One reading: the window, the cut and the coverage must describe the same boot.
        let secondsSinceBoot = secondsSinceBoot()
        let result = try await commandExecutor.run(
            SimulatorCommand(
                executable: xcrunPath,
                arguments: [
                    "simctl", "spawn", udid, "log", "show", "--last",
                    Self.historyWindow(secondsSinceBoot: secondsSinceBoot),
                    "--style", "compact", "--predicate",
                    FrontBoardLineParser.logPredicate,
                ]
            ),
            timeoutNanoseconds: 8_000_000_000
        )
        guard result.termination.succeeded else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not reconcile the foreground iOS application.",
                retryable: true
            )
        }
        // The guest log survives a restart: lines from before this boot name the app that was in
        // front then, not now.
        let lines = Self.linesSinceBoot(
            result.standardOutput.split(separator: "\n").map(String.init),
            secondsSinceBoot: secondsSinceBoot,
            now: Date()
        )
        // What the live stream saw is newer than any history of the same app.
        running = FrontBoardRunningApplications.replay(
            lines,
            complete: Self.historyCoversBoot(secondsSinceBoot: secondsSinceBoot)
        ).overridden(by: running)
        // `log show` takes over a second; a live transition in that window is newer than the
        // history it read, so the live surface stands.
        if liveTransitionCount != transitionsBefore, let liveSurface {
            return try nextObservation(surface: liveSurface, visible: liveVisible)
        }
        let replayed = FrontBoardLineParser.replayVisible(lines)
        // The live stack starts empty; seeding it keeps an app opened before Trail connected
        // in front when a system prompt over it comes and goes.
        if let replayed { visible = replayed }
        return try nextObservation(
            surface: FrontBoardLineParser.surface(replayed),
            visible: replayed?.onScreen ?? []
        )
    }

    /// Whether `historyWindow` reaches back to the boot: then an app the history never saw run
    /// does not run.
    static func historyCoversBoot(secondsSinceBoot: UInt64?) -> Bool {
        guard let secondsSinceBoot else { return false }
        return secondsSinceBoot / 60 + 2 <= 120
    }

    /// Whole minutes covering the boot, plus one for clock skew, at most two hours.
    static func historyWindow(secondsSinceBoot: UInt64?) -> String {
        let cap: UInt64 = 120
        guard let secondsSinceBoot else { return "\(cap)m" }
        return "\(min(cap, secondsSinceBoot / 60 + 2))m"
    }

    /// `lines` from the boot on. The boot is `now - secondsSinceBoot`, three seconds earlier for
    /// the truncated seconds and clock skew (the stale lines this drops are tens of seconds older). Compact lines start with `yyyy-MM-dd HH:mm:ss.SSS` in local time; a line
    /// with no readable timestamp continues the entry before it and is kept or dropped with it.
    /// Everything is kept when the boot is unknown.
    static func linesSinceBoot(
        _ lines: [String],
        secondsSinceBoot: UInt64?,
        now: Date
    ) -> [String] {
        guard let secondsSinceBoot else { return lines }
        let boot = now.addingTimeInterval(-Double(secondsSinceBoot) - 3)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        var keeping = true
        return lines.filter { line in
            if let date = formatter.date(from: String(line.prefix(23))) {
                keeping = date >= boot
            }
            return keeping
        }
    }

    func consume(
        _ line: String,
        continuation: ApplicationContextObservationStream.Continuation
    ) {
        guard let event = FrontBoardLineParser.event(line) else { return }
        liveTransitionCount &+= 1
        let previous = (visible.top, visible.onScreen, running)
        visible.apply(event)
        running.apply(event)
        let top = visible.top
        guard top != previous.0 || visible.onScreen != previous.1 || running != previous.2 else { return }
        pendingHome?.cancel()
        pendingHome = nil
        if let top {
            yield(.application(top), visible: visible.onScreen, to: continuation)
            return
        }
        switch event {
        case .terminated, .home:
            yield(.home, visible: [], to: continuation)
            return
        case .foreground, .background, .onScreen, .offScreen, .focus:
            break
        }
        // Switching apps logs the old one's `Background` before the new one's `Foreground`.
        pendingHome = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
                guard let self else { return }
                await self.emitHomeIfStillEmpty(to: continuation)
            } catch is CancellationError {
                return
            } catch {
                IOSSimulatorLog.runtime.debug(
                    "FrontBoard home-settle task failed: \(error: error)"
                )
            }
        }
    }

    private func emitHomeIfStillEmpty(
        to continuation: ApplicationContextObservationStream.Continuation
    ) {
        pendingHome = nil
        guard visible.top == nil else { return }
        yield(.home, visible: [], to: continuation)
    }

    private func yield(
        _ surface: ApplicationSurface,
        visible: [String],
        to continuation: ApplicationContextObservationStream.Continuation
    ) {
        liveSurface = surface
        liveVisible = visible
        do {
            continuation.yield(try nextObservation(surface: surface, visible: visible))
        } catch {
            continuation.finish(throwing: error)
        }
    }

    private func nextObservation(
        surface: ApplicationSurface,
        visible: [String]
    ) throws -> ApplicationContextObservation {
        sequence &+= 1
        return try ApplicationContextObservation(
            surface: surface,
            visibleApplicationIDs: surface == .home ? [] : visible,
            runState: running.state,
            homeApplicationID: IOSSimulatorProcessIdentity.springBoardBundleIdentifier,
            generation: generation,
            sequence: sequence,
            observedAtMonotonicNanoseconds: clock.now()
        )
    }
}

/// The apps FrontBoard has seen run and end. Measured on iOS 27.2: an app's end logs
/// `task state to: Not Running` and nothing after it; a suspended app keeps logging workspace
/// states (`XX-None`), so every other event of an app means its process exists.
struct FrontBoardRunningApplications: Sendable, Equatable {
    private(set) var running: Set<String> = []
    private(set) var ended: Set<String> = []
    /// The record covers the boot: an app never seen does not run.
    var complete = false

    /// Nil until a history read has seeded the record: before it, the live events alone know
    /// too little to tell an app that ended from one never seen.
    var state: ApplicationRunState? {
        complete || !running.isEmpty || !ended.isEmpty
            ? ApplicationRunState(running: running, ended: ended, complete: complete)
            : nil
    }

    mutating func apply(_ event: FrontBoardLineParser.Event) {
        switch event {
        case let .terminated(identifier):
            running.remove(identifier)
            ended.insert(identifier)
        case let .foreground(identifier), let .background(identifier),
             let .onScreen(identifier, _), let .offScreen(identifier):
            running.insert(identifier)
            ended.remove(identifier)
        case .home, .focus:
            break
        }
    }

    /// This record with every app `newer` saw taken from it.
    func overridden(by newer: Self) -> Self {
        var merged = self
        merged.running = running.subtracting(newer.ended).union(newer.running)
        merged.ended = ended.subtracting(newer.running).union(newer.ended)
        return merged
    }

    static func replay(_ lines: [String], complete: Bool) -> Self {
        var record = Self()
        for line in lines {
            if let event = FrontBoardLineParser.event(line) { record.apply(event) }
        }
        record.complete = complete
        return record
    }
}

public enum FrontBoardLineParser {
    /// Log predicate for authoritative foreground transitions. Since iOS 27, `InputUI` runs its
    /// own FrontBoard workspace and logs `Background` for apps SpringBoard still shows in the
    /// foreground, so only SpringBoard's scene host may drive the foreground surface. Its
    /// workspace states come too: SpringBoard sometimes drops an app from the screen without
    /// logging `Background`, and the workspace state is the only trace left.
    /// SpringBoard's keyboard focus comes too: on a split screen it is the only trace of which
    /// side the person last touched.
    public static let logPredicate =
        "process == \"SpringBoard\" AND ((subsystem == \"com.apple.FrontBoard\" AND (category == \"Process\" OR category == \"ProcessWorkspace\")) OR (subsystem == \"com.apple.SpringBoard\" AND category == \"KeyboardFocus\"))"

    /// SpringBoard surfaces that only show over the Home Screen: in front, no app is.
    static let homeSurfaces: Set<String> = [
        // App Library (iOS 27.2, iPhone Duo).
        "com.apple.DocumentManager.DockFolderViewService",
    ]

    /// System processes whose workspace shows on screen without being an app beside the user's:
    /// the keyboard, drag-and-drop, Spotlight, widgets.
    static let systemSurfaces: Set<String> = [
        "com.apple.InputUI",
        "com.apple.DragUI.druid",
        "com.apple.Spotlight",
    ]

    enum Event: Sendable, Hashable {
        case foreground(String)
        case background(String)
        case terminated(String)
        /// A Home-only surface came forward: no app is in front.
        case home
        /// The app's workspace is on screen (`FV-`), with its focal priority: on a split screen
        /// both apps are `FV-Focal`, the one with focus at the higher priority (101 against 100).
        case onScreen(String, priority: Int)
        /// The app's workspace left the screen but still runs in front (`FG-`), on its way out.
        case offScreen(String)
        /// The keyboard focus moved to this scene: on a split screen, the side last touched.
        case focus(scene: String)
    }

    /// "appSceneTokenWithFocus <old scene> -> <new scene>", scenes named
    /// `…sceneID%3A<bundle id>-<suffix>`; the suffix is a UUID for one app and `default` for
    /// another, so the scene is matched against the apps on screen, not parsed. Measured on iOS
    /// 27.2 (iPhone Duo): logged on each touch on the other side of a split screen, while
    /// FrontBoard logs nothing.
    private static let focusExpression = try! NSRegularExpression(
        pattern: #"appSceneTokenWithFocus .* -> \S*sceneID%3A(\S+)"#
    )

    /// A cold launch logs `Foreground` while the process is still pending, with pid `-1`.
    private static let expression = try! NSRegularExpression(
        pattern: #"\[app<([A-Za-z0-9.\-_]+)>:(-?\d+)\] Setting process (visibility|task state) to: (.+?)\s*$"#
    )

    /// "Workspace state did change: FV-Focal[100] --> XX-None[0]": the new state's kind and
    /// priority. `FV-` is on screen, `FG-` in front but off screen, `BG-` and `XX-` off it.
    private static let workspaceExpression = try! NSRegularExpression(
        pattern: #"\[app<([A-Za-z0-9.\-_]+)>:(-?\d+)\] Workspace state did change: \S+ --> (FV|FG|BG|XX)-\w+\[(\d+)\]"#
    )

    static func event(_ line: String) -> Event? {
        let range = NSRange(line.startIndex..., in: line)
        if let match = focusExpression.firstMatch(in: line, range: range),
           let sceneRange = Range(match.range(at: 1), in: line) {
            return .focus(scene: String(line[sceneRange]))
        }
        if let match = workspaceExpression.firstMatch(in: line, range: range),
           let bundleRange = Range(match.range(at: 1), in: line),
           let kindRange = Range(match.range(at: 3), in: line),
           let priorityRange = Range(match.range(at: 4), in: line) {
            let bundleID = String(line[bundleRange])
            guard !homeSurfaces.contains(bundleID),
                  !systemSurfaces.contains(bundleID),
                  !bundleID.hasPrefix("com.apple.chrono.")
            else { return nil }
            switch line[kindRange] {
            case "FV": return Int(line[priorityRange]).map { .onScreen(bundleID, priority: $0) }
            case "FG": return .offScreen(bundleID)
            default: return .background(bundleID)
            }
        }
        guard let match = expression.firstMatch(in: line, range: range),
              let bundleRange = Range(match.range(at: 1), in: line),
              let fieldRange = Range(match.range(at: 3), in: line),
              let valueRange = Range(match.range(at: 4), in: line)
        else { return nil }
        let bundleID = String(line[bundleRange])
        guard !bundleID.hasPrefix("com.apple.chrono."),
              !bundleID.localizedCaseInsensitiveContains("WidgetRenderer")
        else { return nil }
        let field = line[fieldRange]
        let value = line[valueRange]
        if homeSurfaces.contains(bundleID) {
            return field == "visibility" && value == "Foreground" ? .home : nil
        }
        if field == "visibility", value == "Foreground" { return .foreground(bundleID) }
        if field == "visibility", value == "Background" { return .background(bundleID) }
        if field == "task state", value == "Not Running" { return .terminated(bundleID) }
        return nil
    }

    /// The app with focus and its process, for a Tool that samples it (Performance).
    public struct ForegroundProcess: Sendable, Hashable {
        public let applicationID: String
        public let processID: Int
    }

    /// The app with focus in `lines`, the same one the application context reports, with its
    /// last known process; `nil` when no app is in front or its process never ran.
    public static func foregroundProcess(in lines: [String]) -> ForegroundProcess? {
        guard let top = replayVisible(lines)?.top, let processID = processID(of: top, in: lines)
        else { return nil }
        return ForegroundProcess(applicationID: top, processID: processID)
    }

    /// The app's last positive pid in the log; a cold launch logs `-1` until the process exists.
    static func processID(of bundleID: String, in lines: [String]) -> Int? {
        let tag = "[app<\(bundleID)>:"
        var processID: Int?
        for line in lines {
            guard let start = line.range(of: tag),
                  let end = line[start.upperBound...].firstIndex(of: "]"),
                  let value = Int(line[start.upperBound ..< end]), value > 0
            else { continue }
            processID = value
        }
        return processID
    }

    static func replay(_ lines: [String]) -> ApplicationSurface {
        surface(replayVisible(lines))
    }

    /// `nil` when no transition was logged: unknown, not Home.
    static func replayVisible(_ lines: [String]) -> FrontBoardVisibleApplications? {
        var visible = FrontBoardVisibleApplications()
        var sawTransition = false
        for line in lines {
            guard let event = event(line) else { continue }
            sawTransition = true
            visible.apply(event)
        }
        return sawTransition ? visible : nil
    }

    static func surface(_ visible: FrontBoardVisibleApplications?) -> ApplicationSurface {
        guard let visible else { return .unknown }
        return visible.top.map(ApplicationSurface.application) ?? .home
    }
}

/// Apps SpringBoard shows, oldest first. A system prompt (the Contacts limited-access sheet, for
/// one) runs as its own app on top of the one that asked; when it goes away the asking app is
/// still in front without logging `Foreground` again, so the surface falls back to it, not Home.
///
/// The workspace states tell which apps are on screen: `FV-`, the one brought forward last at the
/// higher priority (101 against 100 on a split screen). A touch on the other side changes no
/// workspace state; only SpringBoard's keyboard focus follows it, so focus is the app that last
/// took the keyboard focus while on screen, else the highest priority.
struct FrontBoardVisibleApplications: Sendable {
    private var stack: [String] = []
    /// On-screen apps by workspace priority, with the order their state last changed.
    private var screen: [String: (priority: Int, order: UInt64)] = [:]
    private var order: UInt64 = 0
    /// The app that last took SpringBoard's keyboard focus.
    private var focused: String?

    /// The app with focus.
    var top: String? { onScreen.first ?? stack.last }

    /// Every app on screen, the focused one first; the top of the stack when no workspace state
    /// was seen for it.
    var onScreen: [String] {
        var ranked = screen
            .sorted { ($0.value.priority, $0.value.order) > ($1.value.priority, $1.value.order) }
            .map(\.key)
        if let focused, let index = ranked.firstIndex(of: focused) {
            ranked.insert(ranked.remove(at: index), at: 0)
        }
        if ranked.isEmpty, let last = stack.last { return [last] }
        return ranked
    }

    mutating func apply(_ event: FrontBoardLineParser.Event) {
        switch event {
        case let .foreground(identifier):
            stack.removeAll { $0 == identifier }
            stack.append(identifier)
        case let .background(identifier), let .terminated(identifier):
            stack.removeAll { $0 == identifier }
            screen[identifier] = nil
            if focused == identifier { focused = nil }
        case let .onScreen(identifier, priority):
            order &+= 1
            screen[identifier] = (priority, order)
        case let .offScreen(identifier):
            screen[identifier] = nil
            if focused == identifier { focused = nil }
        case let .focus(scene):
            // The scene of an app on screen; another scene (Home, a system surface) leaves the
            // focus where it was.
            if let owner = screen.keys
                .filter({ scene.hasPrefix($0 + "-") })
                .max(by: { $0.count < $1.count }) {
                focused = owner
            }
        case .home:
            stack.removeAll()
            screen.removeAll()
            focused = nil
        }
    }
}
