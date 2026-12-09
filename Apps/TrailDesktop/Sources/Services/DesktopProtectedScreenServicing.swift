import Foundation
import TrailClient

/// Reads whether the device shows a screen hidden from captures.
protocol DesktopProtectedScreenServicing: Sendable {
    /// The protected screen in front, or nil when nothing is hidden.
    func protectedScreen(deviceID: String) async throws -> DesktopProtectedScreen?
    /// The same read, saying also when this device's mirror shows protected screens anyway (the
    /// Android Emulator): then nothing ever stands in for them.
    func protectedScreenRead(deviceID: String) async throws -> DesktopProtectedScreenRead
    /// The same read pushed by the daemon (`protectedScreen` topic): the current reading, then
    /// every change. The client below reconnects and resubscribes on its own; the stream never needs
    /// reopening, and a failed reading is a value, not the end.
    func observeProtectedScreen(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopProtectedScreenReading>, any Error>
}

/// One protected-screen reading the daemon pushed: the read, or why it failed this time.
typealias DesktopProtectedScreenReading = Result<DesktopProtectedScreenRead, any Error>

/// One protected-screen read for the mirror.
enum DesktopProtectedScreenRead: Hashable, Sendable {
    /// The protected screen in front (black in the mirror), or nil when nothing is hidden.
    case hidden(DesktopProtectedScreen?)
    /// The mirror shows this device's protected screens: no notice is needed, now or later.
    case shownByMirror
}

extension DesktopProtectedScreenServicing {
    func protectedScreenRead(deviceID: String) async throws -> DesktopProtectedScreenRead {
        .hidden(try await protectedScreen(deviceID: deviceID))
    }

    /// Finite compatibility bootstrap for services without the observation channel: one reading,
    /// then the end. Never add a timer here: the observation is the only poll.
    func observeProtectedScreen(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopProtectedScreenReading>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    continuation.yield(.value(.success(try await service.protectedScreenRead(deviceID: deviceID))))
                    continuation.finish()
                } catch {
                    DesktopLog.runtime.debug(
                        "Finite protected screen read failed device=\(deviceID, privacy: .id) error=\(error: error)"
                    )
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }

}

extension TrailDesktopService: DesktopProtectedScreenServicing {
    func protectedScreen(deviceID: String) async throws -> DesktopProtectedScreen? {
        switch try await protectedScreenRead(deviceID: deviceID) {
        case let .hidden(screen): screen
        case .shownByMirror: nil
        }
    }

    func protectedScreenRead(deviceID: String) async throws -> DesktopProtectedScreenRead {
        Self.protectedScreenRead(
            try await client.protectedScreenResult(deviceID: deviceID),
            deviceID: deviceID
        )
    }

    func observeProtectedScreen(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopProtectedScreenReading>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ProtectedScreenResult>>.protectedScreen(
                deviceID: deviceID
            )),
            topic: "protectedScreen"
        ) { (reading: TrailObservedReading<ProtectedScreenResult>) -> DesktopProtectedScreenReading in
            switch reading {
            case let .available(result): .success(Self.protectedScreenRead(result, deviceID: deviceID))
            case let .unavailable(error): .failure(error)
            }
        }
    }

    /// One read as the mirror needs it, the same for the finite read and the observation.
    static func protectedScreenRead(
        _ result: ProtectedScreenResult,
        deviceID: String
    ) -> DesktopProtectedScreenRead {
        // The Emulator's own capture draws FLAG_SECURE windows: the mirror shows the lock screen
        // itself, so the black-screen notices are for devices whose capture hides them.
        if result.captureShowsProtectedScreens {
            DesktopLog.runtime.debug(
                "Protected screens are visible in the mirror; no notice device=\(deviceID, privacy: .id)"
            )
            return .shownByMirror
        }
        let screen = result.protectedScreen
        // A swipe-only lock screen is not FLAG_SECURE: the mirror shows it, so it gets no black-screen
        // notice (the daemon, CLI and MCP still report it as the device being locked).
        if let screen, screen.isSwipeLock {
            DesktopLog.runtime.debug(
                "Swipe-only lock screen is visible in the mirror; no notice device=\(deviceID, privacy: .id)"
            )
            return .hidden(nil)
        }
        return .hidden(screen.map(Self.protectedScreen))
    }

    static func protectedScreen(_ screen: ProtectedScreen) -> DesktopProtectedScreen {
        let kind: DesktopProtectedScreen.Kind = switch screen.kind {
        case .lockScreen: .lockScreen(screen.credential.flatMap(lockCredential))
        case .credentialConfirmation: .credentialConfirmation(screen.credential.flatMap(lockCredential))
        case .biometricPrompt: .biometricPrompt
        case .application: .application
        }
        return DesktopProtectedScreen(
            kind: kind,
            packageName: screen.packageName,
            keyboardShown: screen.keyboardShown
        )
    }

    /// `swipe` has no entry to type into; it never reaches here (filtered above) and reads as unknown.
    private static func lockCredential(_ credential: ProtectedScreen.Credential) -> DesktopLockCredential? {
        switch credential {
        case .pin: .pin
        case .password: .password
        case .pattern: .pattern
        case .swipe: nil
        }
    }
}
