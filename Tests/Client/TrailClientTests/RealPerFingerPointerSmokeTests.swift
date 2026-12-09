import Foundation
import Testing
@testable import TrailClient

/// Live per-finger frames against a real daemon and a booted device: fingers that come down and lift one by
/// one. Off unless `TRAIL_RUN_PER_FINGER_SMOKE=1`; the device's app (a touch probe) shows what arrived.
@Suite("Real per-finger pointer smoke", .serialized)
struct RealPerFingerPointerSmokeTests {
    @Test("a pinch that starts with one finger, then one finger lifts and the other keeps dragging")
    func pinchThenLiftOneFinger() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TRAIL_RUN_PER_FINGER_SMOKE"] == "1" else { return }
        let deviceID = try #require(environment["TRAIL_PER_FINGER_DEVICE"])
        let home = try #require(environment["TRAIL_HOME"])
        let client = TrailClient(
            configuration: TrailClientConfiguration(dataDirectory: URL(fileURLWithPath: home, isDirectory: true)),
            clientKind: .test,
            clientInstanceID: "per-finger-smoke"
        )
        let stream = try await client.openScreenStream(deviceID: deviceID)
        let consumer = Task { for try await _ in stream.events {} }
        defer { consumer.cancel() }

        let gestureID = "per-finger-\(UUID().uuidString.lowercased())"
        var sequence: UInt64 = 0
        func send(_ contacts: [(UInt8, ScreenPointerPhase, Double, Double)]) async throws {
            sequence += 1
            try await stream.sendPointer(ScreenPointerEvent(
                gestureID: gestureID,
                sequence: sequence,
                contacts: contacts.map { try ScreenPointerContact(id: $0.0, phase: $0.1, point: NormalizedPoint(x: $0.2, y: $0.3)) }
            ))
            try await Task.sleep(for: .milliseconds(16))
        }

        // Finger 0 lands mid-screen and moves a little.
        try await send([(0, .began, 0.45, 0.5)])
        for step in 1 ... 5 { try await send([(0, .moved, 0.45 - Double(step) * 0.002, 0.5)]) }
        // Finger 1 joins: a pinch outwards.
        try await send([(0, .moved, 0.44, 0.5), (1, .began, 0.56, 0.5)])
        for step in 1 ... 20 {
            let spread = Double(step) * 0.01
            try await send([(0, .moved, 0.44 - spread, 0.5), (1, .moved, 0.56 + spread, 0.5)])
        }
        // Finger 0 lifts; finger 1 keeps dragging down.
        try await send([(0, .ended, 0.24, 0.5), (1, .moved, 0.76, 0.5)])
        for step in 1 ... 20 { try await send([(1, .moved, 0.76, 0.5 + Double(step) * 0.01)]) }
        try await send([(1, .ended, 0.76, 0.7)])
        try await stream.close()
    }

    @Test("two fingers down together lift together, then two fingers lift one at a time")
    func liftTogetherAndApart() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TRAIL_RUN_PER_FINGER_SMOKE"] == "1" else { return }
        let deviceID = try #require(environment["TRAIL_PER_FINGER_DEVICE"])
        let home = try #require(environment["TRAIL_HOME"])
        let client = TrailClient(
            configuration: TrailClientConfiguration(dataDirectory: URL(fileURLWithPath: home, isDirectory: true)),
            clientKind: .test,
            clientInstanceID: "per-finger-smoke-lift"
        )
        let stream = try await client.openScreenStream(deviceID: deviceID)
        let consumer = Task { for try await _ in stream.events {} }
        defer { consumer.cancel() }
        for apart in [false, true] {
            let gestureID = "per-finger-\(UUID().uuidString.lowercased())"
            var sequence: UInt64 = 0
            func send(_ contacts: [(UInt8, ScreenPointerPhase, Double, Double)]) async throws {
                sequence += 1
                try await stream.sendPointer(ScreenPointerEvent(
                    gestureID: gestureID,
                    sequence: sequence,
                    contacts: contacts.map { try ScreenPointerContact(id: $0.0, phase: $0.1, point: NormalizedPoint(x: $0.2, y: $0.3)) }
                ))
                try await Task.sleep(for: .milliseconds(16))
            }
            try await send([(0, .began, 0.4, 0.4), (1, .began, 0.6, 0.6)])
            for step in 1 ... 5 { try await send([(0, .moved, 0.4, 0.4 + Double(step) * 0.01), (1, .moved, 0.6, 0.6 + Double(step) * 0.01)]) }
            if apart {
                try await send([(0, .moved, 0.4, 0.45), (1, .ended, 0.6, 0.65)])
                try await send([(0, .ended, 0.4, 0.45)])
            } else {
                try await send([(0, .ended, 0.4, 0.45), (1, .ended, 0.6, 0.65)])
            }
            try await Task.sleep(for: .milliseconds(300))
        }
        try await stream.close()
    }

    @Test("a single finger that is cancelled lifts on the device, from an edge and from mid-screen")
    func cancelledSingleFingerLifts() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["TRAIL_RUN_PER_FINGER_SMOKE"] == "1" else { return }
        let deviceID = try #require(environment["TRAIL_PER_FINGER_DEVICE"])
        let home = try #require(environment["TRAIL_HOME"])
        let client = TrailClient(
            configuration: TrailClientConfiguration(dataDirectory: URL(fileURLWithPath: home, isDirectory: true)),
            clientKind: .test,
            clientInstanceID: "per-finger-smoke-cancel"
        )
        let stream = try await client.openScreenStream(deviceID: deviceID)
        let consumer = Task { for try await _ in stream.events {} }
        defer { consumer.cancel() }
        let startY = Double(environment["TRAIL_PER_FINGER_START_Y"] ?? "0.5") ?? 0.5
        let gestureID = "per-finger-\(UUID().uuidString.lowercased())"
        var sequence: UInt64 = 0
        func send(_ phase: ScreenPointerPhase, _ y: Double) async throws {
            sequence += 1
            try await stream.sendPointer(ScreenPointerEvent(
                gestureID: gestureID, sequence: sequence,
                contacts: [try ScreenPointerContact(id: 0, phase: phase, point: NormalizedPoint(x: 0.5, y: y))]
            ))
            try await Task.sleep(for: .milliseconds(16))
        }
        try await send(.began, startY)
        for step in 1 ... 10 { try await send(.moved, startY - Double(step) * 0.02) }
        try await send(environment["TRAIL_PER_FINGER_END"] == "ended" ? .ended : .cancelled, startY - 0.2)
        try await Task.sleep(for: .milliseconds(300))
        try await stream.close()
    }
}
