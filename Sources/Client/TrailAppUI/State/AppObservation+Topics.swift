import Foundation
import TrailClient

/// The topics both apps follow, mapped once: each app's service hands the client's stream to the
/// controller through these, so the mapping of a reading cannot drift between the Mac and the phone.
extension AppObservation {
    /// The `rotationLock` topic of one device as results: a device without the
    /// setting reads as a failure value, not the end of the stream.
    public static func rotationLock(
        _ client: TrailClient,
        deviceID: String
    ) -> AsyncThrowingStream<AppObserved<Result<DeviceRotationLockState, any Error>>, any Error> {
        stream(
            client.observe(TrailObservationTopic<TrailObservedReading<DeviceRotationLockResult>>.deviceRotationLock(
                deviceID: deviceID
            )),
            topic: "rotationLock"
        ) { (reading: TrailObservedReading<DeviceRotationLockResult>) -> Result<DeviceRotationLockState, any Error> in
            switch reading {
            case let .available(result): .success(result.state)
            case let .unavailable(error): .failure(error)
            }
        }
    }

    /// The `soundOutput` topic: where the device plays on the Mac.
    public static func soundOutput(
        _ client: TrailClient, deviceID: String
    ) -> AsyncThrowingStream<AppObserved<SoundOutputState>, any Error> {
        stream(client.observe(TrailObservationTopic<SoundOutputState>.soundOutput(deviceID: deviceID)), topic: "soundOutput") { $0 }
    }

    /// The `deviceArt` topic: the shell art the daemon downloaded.
    public static func deviceArt(_ client: TrailClient) -> AsyncThrowingStream<AppObserved<DeviceArtState>, any Error> {
        stream(client.observe(.deviceArt), topic: "deviceArt") { $0 }
    }

    public static func mirrorReader(
        _ client: TrailClient, deviceID: String
    ) -> AsyncThrowingStream<AppObserved<Bool?>, any Error> {
        stream(
            client.observe(TrailObservationTopic<TrailObservedReading<ScreenReaderStateResult>>.screenReader(
                deviceID: deviceID
            )),
            topic: "screenReader"
        ) { reading in
            guard case let .available(result) = reading else { return nil }
            return result.state.enabled
        }
    }

    /// The `deviceDrivers` topic: who uses the device.
    public static func deviceDrivers(
        _ client: TrailClient,
        deviceID: String
    ) -> AsyncThrowingStream<AppObserved<DeviceDrivers>, any Error> {
        stream(
            client.observe(TrailObservationTopic<DeviceDrivers>.deviceDrivers(deviceID: deviceID)),
            topic: "deviceDrivers"
        ) { $0 }
    }

    /// The `scenarioRun` topic: the device's latest Scenario Run, whoever started it.
    public static func scenarioRun(
        _ client: TrailClient,
        deviceID: String
    ) -> AsyncThrowingStream<AppObserved<TrailScenarioRunResult>, any Error> {
        stream(
            client.observe(TrailObservationTopic<TrailScenarioRunResult>.scenarioRun(deviceID: deviceID)),
            topic: "scenarioRun"
        ) { $0 }
    }
}
