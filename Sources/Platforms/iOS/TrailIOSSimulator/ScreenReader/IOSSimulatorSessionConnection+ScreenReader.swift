import Foundation
import TrailRuntime

/// The Session's VoiceOver surface for the screen reader tool: the resident helper for
/// state, commands and cursor, and the Session's own HID for a finger on the screen.
package protocol IOSScreenReaderConnection: DeviceSessionConnection {
    /// The Session's VoiceOver, or `capabilityUnavailable` when this composition wired none.
    func voiceOverController() async throws -> IOSSimulatorVoiceOver
    /// Turns VoiceOver on or off; on opens the Session's HID connection first (VoiceOver drops
    /// touches from a connection that came later). Returns the state read back.
    func setVoiceOverEnabled(_ enabled: Bool) async throws -> Bool
    /// One finger on a point, through the same HID as every other touch: VoiceOver focuses what is
    /// under it.
    func voiceOverTap(at point: NormalizedPoint) async throws
}

extension IOSSimulatorSessionConnection: ScreenReaderStateConnection, RuntimeShutdownPreparingConnection,
    IOSScreenReaderConnection
{
    func screenReaderState() async throws -> ScreenReaderState? {
        guard let voiceOver else { return nil }
        return ScreenReaderState(enabled: await voiceOver.observedEnabled(), reader: .voiceOver)
    }

    func prepareForRuntimeShutdown() async {
        await voiceOver?.restore(.runtimeShutdown)
    }

    /// Puts VoiceOver back off when a daemon that died had turned it on. Before the first
    /// lease, so nothing reads the old state.
    func restoreVoiceOverLeftByDeadDaemon() async {
        await voiceOver?.restore(.acquisition)
    }

    package func voiceOverController() async throws -> IOSSimulatorVoiceOver {
        try requireAvailable()
        guard let voiceOver else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "This Trail has no VoiceOver helper wired for the iOS Simulator.",
                details: [.init(key: "capability", value: "screenReader")]
            )
        }
        return voiceOver
    }

    /// A Session that found VoiceOver on (a daemon restart, a Session after idleness, VoiceOver
    /// turned on outside Trail) opened its HID connection after VoiceOver started, and VoiceOver
    /// drops touches from it. Before the first touch: the connection, then VoiceOver off and on
    /// again. The reader ends as it was; only its speech says it restarted.
    func rebindVoiceOverToTouchIfNeeded() async throws {
        guard voiceOverPredatesTouch, let voiceOver else { return }
        voiceOverPredatesTouch = false
        guard await voiceOver.observedEnabled() else { return }
        try await prepareInteractiveInput()
        IOSSimulatorLog.runtime.debug(
            "VoiceOver predates this Session's HID connection; restarting it before the first touch device=\(self.deviceID, privacy: .id)"
        )
        try await voiceOver.restartForNewTouchConnection()
    }

    static func isTouch(_ action: PhysicalInputAction) -> Bool {
        switch action {
        case .tap, .doubleTap, .longPress, .swipe, .drag, .back: true
        default: false
        }
    }

    package func setVoiceOverEnabled(_ enabled: Bool) async throws -> Bool {
        let voiceOver = try await voiceOverController()
        if enabled { try await prepareInteractiveInput() }
        let state = try await voiceOver.setEnabled(enabled)
        // Started (or stopped) after this Session's HID connection: nothing to restart.
        voiceOverPredatesTouch = false
        return state
    }

    package func voiceOverTap(at point: NormalizedPoint) async throws {
        _ = try await performInput(
            PlatformInputActionRequest(
                actionID: "screen-reader-cursor-\(UUID().uuidString.lowercased())",
                action: .physical(.tap(point: point))
            )
        )
    }
}
