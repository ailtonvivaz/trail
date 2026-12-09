import Foundation
import TrailClient
import TrailMedia

/// The fold driver's device calls over a `TrailClient`: the local daemon for Trail Desktop, the
/// paired Mac's for Trail Remote. A pose sweeps the hinge as Device Hub does
/// (`FoldMirrorController.poseSweepMilliseconds`), so the 3D model and the device move together.
public struct TrailClientFoldService: FoldDeviceServicing {
    private let client: TrailClient

    public init(client: TrailClient) {
        self.client = client
    }

    public func deviceFold(deviceID: String) async throws -> MirrorDeviceFold {
        MirrorDeviceFold(try await client.deviceFold(deviceID: deviceID).state)
    }

    public func changeDevicePose(deviceID: String, pose: FoldPoseName) async throws -> MirrorDeviceFold {
        MirrorDeviceFold(try await client.changeDeviceFold(
            deviceID: deviceID,
            target: .pose(DevicePose(pose)),
            sweepMilliseconds: FoldMirrorController.poseSweepMilliseconds
        ).after)
    }

    public func observeDeviceFold(deviceID: String) -> AsyncThrowingStream<MirrorFoldObservation, any Error> {
        let observations = client.observe(
            TrailObservationTopic<TrailObservedReading<DeviceFoldResult>>.deviceFold(deviceID: deviceID)
        )
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await observed in observations {
                        switch observed {
                        case let .value(.available(result), _):
                            continuation.yield(.available(MirrorDeviceFold(result.state)))
                        case let .value(.unavailable(error), _):
                            continuation.yield(.unavailable(error))
                        case let .stale(error):
                            continuation.yield(.stale(error))
                        default:
                            // A state topic: flow events never arrive; `current` keeps the fold shown.
                            continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func screenInfo(deviceID: String) async throws -> MirrorScreenGeometry {
        MirrorScreenGeometry(try await client.screenInfo(deviceID: deviceID).geometry)
    }
}
