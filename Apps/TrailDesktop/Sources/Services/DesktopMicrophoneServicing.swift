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
    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws
    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws
    func deleteMicrophonePreset(id: String, applicationID: String) async throws
    func installMicrophoneDriver() async throws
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

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws {
        throw DesktopMicrophoneUnavailable()
    }

    func installMicrophoneDriver() async throws {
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

    func setMicrophone(_ selection: MicrophoneSelection, deviceID: String) async throws {
        _ = try await client.setMicrophone(selection, deviceID: deviceID)
    }

    func saveMicrophonePreset(_ preset: MicrophonePreset) async throws {
        _ = try await client.saveMicrophonePreset(preset)
    }

    func deleteMicrophonePreset(id: String, applicationID: String) async throws {
        _ = try await client.deleteMicrophonePreset(id: id, applicationID: applicationID)
    }

    func installMicrophoneDriver() async throws {
        _ = try await client.changeMicrophoneDriver(.install)
    }
}
