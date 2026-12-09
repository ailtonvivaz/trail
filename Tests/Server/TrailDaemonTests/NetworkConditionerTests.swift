import Foundation
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

@Suite("Network conditioner")
struct NetworkConditionerTests {
    @Test("built-in profiles are canonical and custom conditions validate")
    func canonicalProfiles() throws {
        #expect(try NetworkCondition.preset(.unlimited) == .unlimited)
        #expect(try NetworkCondition.preset(.wifi).downKbps == 40_000)
        #expect(try NetworkCondition.preset(.fourG).latencyMilliseconds == 50)
        #expect(try NetworkCondition.preset(.threeG).upKbps == 1_500)
        #expect(try NetworkCondition.preset(.edge).downKbps == 240)
        #expect(try NetworkCondition.preset(.offline).offline)

        #expect(throws: TrailError.self) {
            _ = try NetworkCondition(
                profile: .edge,
                downKbps: 1_000,
                upKbps: 1_000,
                latencyMilliseconds: 10
            )
        }
        #expect(throws: TrailError.self) {
            _ = try NetworkCondition(
                profile: .custom,
                downKbps: 1_000,
                upKbps: 1_000,
                latencyMilliseconds: 10,
                loss: 1.1
            )
        }
    }

    @Test("condition state wire names match the Node oracle")
    func wireNames() throws {
        let state = try NetworkConditionState(
            trafficID: "traffic-wire",
            condition: .preset(.fourG),
            generation: 7
        )
        let encoded = try JSONEncoder().encode(state)
        let object = try #require(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        #expect(object["trafficId"] as? String == "traffic-wire")
        let condition = try #require(object["condition"] as? [String: Any])
        #expect(condition["profile"] as? String == "4g")
        #expect(condition["latencyMs"] as? Int == 50)
        #expect(condition["latencyMilliseconds"] == nil)
    }

    @Test("Edge shares one aggregate bandwidth budget across admitted flows")
    func aggregateBudget() throws {
        let now = LockedMonotonicClock(1_000_000_000)
        let coordinator = NetworkConditionCoordinator(
            clock: NetworkConditionerClock(nowNanoseconds: { now.value })
        )
        _ = try coordinator.apply(.preset(.edge))
        let first = coordinator.admitFlow()
        let second = coordinator.admitFlow()

        #expect(first.reserveDownload(byteCount: 1_000_000) == 33_333_333_334)
        #expect(second.reserveDownload(byteCount: 1_000_000) == 66_666_666_668)
        #expect(first.reserveRoundTrip() == 400_000_000)
    }

    @Test("profile replacement resets gates and admitted flows keep their snapshot")
    func immutableFlowSnapshot() throws {
        let now = LockedMonotonicClock(10_000)
        let coordinator = NetworkConditionCoordinator(
            clock: NetworkConditionerClock(nowNanoseconds: { now.value })
        )
        let edgeState = try coordinator.apply(.preset(.edge))
        let edgeFlow = coordinator.admitFlow()
        let fourGState = try coordinator.apply(.preset(.fourG))
        let fourGFlow = coordinator.admitFlow()

        #expect(edgeState.generation == 1)
        #expect(fourGState.generation == 2)
        #expect(edgeFlow.condition.profile == .edge)
        #expect(fourGFlow.condition.profile == .fourG)
        #expect(edgeFlow.reserveUpload(byteCount: 1_000_000) == 33_333_333_334)
        #expect(fourGFlow.reserveUpload(byteCount: 1_000_000) == 666_666_667)
    }

    @Test("offline and deterministic loss reject a flow with distinct diagnostics")
    func rejectionDiagnostics() throws {
        let coordinator = NetworkConditionCoordinator(randomUnitInterval: { 0 })
        _ = try coordinator.apply(.preset(.offline))
        #expect(coordinator.admitFlow().rejection == .offline)

        let loss = try NetworkCondition(
            profile: .custom,
            downKbps: 0,
            upKbps: 0,
            latencyMilliseconds: 0,
            loss: 1
        )
        _ = try coordinator.apply(loss)
        #expect(coordinator.admitFlow().rejection == .loss)

        _ = try coordinator.clear()
        #expect(coordinator.admitFlow().rejection == nil)
    }
}

private final class LockedMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: UInt64

    init(_ value: UInt64) {
        storage = value
    }

    var value: UInt64 {
        lock.withLock { storage }
    }
}
