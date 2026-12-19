import Foundation
import TrailClient

/// What the Microphone tab reads and changes: the device's microphone source (topic `microphone`),
/// the app's saved sources (topic `microphonePresets`) and Trail Microphone, the driver simulators
/// read file and speech sources from. The same client calls the CLI and MCP make.
protocol DesktopMicrophoneServicing: Sendable {
    func observeMicrophone(deviceID: String) async -> AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error>
    func observeMicrophonePresets(
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error>
    /// The live level of one of the Mac's inputs (topic `microphoneInputLevel`); the daemon keeps it
    /// open only while this is followed.
    func observeMicrophoneInputLevel(input: String?) async -> AsyncThrowingStream<DesktopObserved<MicrophoneInputLevel>, any Error>
    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws
    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws
    func deleteMicrophonePreset(id: String, applicationID: String) async throws
    /// Trail Microphone's status and the open simulators; never prompts.
    func microphoneDriver() async throws -> MicrophoneDriverState
    /// Trail Microphone's status as the daemon pushes it (topic `microphoneDriver`): a snapshot on
    /// subscribe, then every change.
    func microphoneDriverChanges() async -> AsyncThrowingStream<DesktopObserved<MicrophoneDriverState>, any Error>
    /// Installs (or updates) or removes Trail Microphone; the state after it. With `restartSimulators`
    /// the daemon restarts the simulators the change left without sound.
    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]
    ) async throws -> MicrophoneDriverState
}

extension DesktopMicrophoneServicing {
    /// Services without a microphone: the streams end at once and every change fails.
    func observeMicrophone(deviceID: String) async -> AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: DesktopMicrophoneUnavailable()) }
    }

    func observeMicrophonePresets(
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: DesktopMicrophoneUnavailable()) }
    }

    func observeMicrophoneInputLevel(input: String?) async -> AsyncThrowingStream<DesktopObserved<MicrophoneInputLevel>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: DesktopMicrophoneUnavailable()) }
    }

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func microphoneDriver() async throws -> MicrophoneDriverState {
        throw DesktopMicrophoneUnavailable()
    }

    func microphoneDriverChanges() async -> AsyncThrowingStream<DesktopObserved<MicrophoneDriverState>, any Error> {
        AsyncThrowingStream { $0.finish(throwing: DesktopMicrophoneUnavailable()) }
    }

    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]
    ) async throws -> MicrophoneDriverState {
        throw DesktopMicrophoneUnavailable()
    }
}

struct DesktopMicrophoneUnavailable: Error {}

extension TrailDesktopService: DesktopMicrophoneServicing {
    func observeMicrophone(deviceID: String) async -> AsyncThrowingStream<DesktopObserved<MicrophoneState>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<MicrophoneState>.microphone(deviceID: deviceID)),
            topic: "microphone"
        ) { $0 }
    }

    func observeMicrophonePresets(
        applicationID: String
    ) async -> AsyncThrowingStream<DesktopObserved<MicrophonePresetCollection>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<MicrophonePresetCollection>.microphonePresets(
                applicationID: applicationID
            )),
            topic: "microphonePresets"
        ) { $0 }
    }

    func observeMicrophoneInputLevel(input: String?) async -> AsyncThrowingStream<DesktopObserved<MicrophoneInputLevel>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<MicrophoneInputLevel>.microphoneInputLevel(input: input)),
            topic: "microphoneInputLevel"
        ) { $0 }
    }

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws {
        _ = try await client.setMicrophone(selection, deviceID: deviceID)
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws {
        _ = try await client.saveMicrophonePreset(preset)
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws {
        _ = try await client.deleteMicrophonePreset(id: id, applicationID: applicationID)
    }

    func microphoneDriver() async throws -> MicrophoneDriverState {
        try await client.microphoneDriver()
    }

    func microphoneDriverChanges() async -> AsyncThrowingStream<DesktopObserved<MicrophoneDriverState>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<MicrophoneDriverState>.microphoneDriver),
            topic: "microphoneDriver"
        ) { $0 }
    }

    func changeMicrophoneDriver(
        _ action: MicrophoneDriverAction,
        restartSimulators: Bool,
        confirmedSimulatorIDs: [String]
    ) async throws -> MicrophoneDriverState {
        try await client.changeMicrophoneDriver(
            action, restartSimulators: restartSimulators, confirmedSimulatorIDs: confirmedSimulatorIDs
        )
    }
}
