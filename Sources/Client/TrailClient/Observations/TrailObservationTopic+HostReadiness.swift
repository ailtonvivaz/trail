import Foundation
import TrailAPITypes

extension TrailObservationTopic where Value == HostReadinessReport {
    /// The Doctor's host readiness (what `GET /v0/doctor` returns): the snapshot on subscribe and
    /// every change after it, from the device catalog, platform setup, the adb local-network evidence
    /// or a frame repair. Global; no poll on the client.
    public static var hostReadiness: TrailObservationTopic<HostReadinessReport> {
        TrailObservationTopic(name: "hostReadiness", wire: Components.Schemas.HostReadinessResponse.self) {
            try GeneratedModelMapper.hostReadiness($0)
        }
    }
}
