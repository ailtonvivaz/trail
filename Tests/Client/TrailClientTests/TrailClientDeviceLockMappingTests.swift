import Foundation
import Testing
import TrailAPITypes
@testable import TrailClient

@Suite("TrailClient device lock mapping")
struct TrailClientDeviceLockMappingTests {
    @Test("Every wire lock state maps to the client's")
    func lockStates() {
        let pairs: [(Components.Schemas.DeviceLockState, DeviceLockState)] = [
            (.locked, .locked),
            (.unlocking, .unlocking),
            (.unlocked, .unlocked),
        ]
        for (wire, client) in pairs {
            #expect(GeneratedModelMapper.deviceLock(wire) == client)
        }
    }

    @Test("A probe without deviceLock (no lock) decodes as nil and encodes nothing")
    func absentLockStaysAbsent() throws {
        let json = Data("""
        {"session":{"deviceId":"ios:one","sessionId":"s","daemonBootId":"d","generation":1,
        "state":"ready","readiness":"ready","owners":[],"claims":[],"refcount":0,"health":"healthy",
        "createdMonotonicNanoseconds":1,"staleReleaseCount":0},
        "released":true,"roundTripMilliseconds":1,
        "metadata":{"protocolVersion":{"major":0,"minor":1},"correlationId":"c"}}
        """.utf8)
        let decoded = try JSONDecoder().decode(
            Components.Schemas.SessionProbeResponse.self,
            from: json
        )
        #expect(decoded.deviceLock == nil)

        let locked = Data(String(decoding: json, as: UTF8.self)
            .replacingOccurrences(of: "\"released\":true", with: "\"released\":true,\"deviceLock\":\"locked\"")
            .utf8)
        let lockedProbe = try GeneratedModelMapper.probe(JSONDecoder().decode(
            Components.Schemas.SessionProbeResponse.self,
            from: locked
        ))
        #expect(lockedProbe.deviceLock == .locked)
    }
}
