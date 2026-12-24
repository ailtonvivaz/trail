import Foundation
import Logging
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon screen stream WebSocket wire")
struct DaemonScreenStreamWireTests {
    private struct TextEvent: Decodable {
        struct Version: Decodable {
            let major: UInt16
            let minor: UInt16
        }

        struct Statistics: Decodable {
            let transport: Transport

            struct Transport: Decodable {
                let writtenMediaCount: UInt64
                let bufferedElementCount: UInt64
                let activeStreamTaskCount: UInt64
                let queueNanoseconds: Histogram
                let writeNanoseconds: Histogram
            }

            struct Histogram: Decodable {
                let sampleCount: UInt64
                let cumulativeBucketCounts: [UInt64]
            }
        }

        struct ErrorDetail: Decodable, Equatable {
            let key: String
            let value: String
        }

        let version: Version
        let sequence: UInt64
        let type: String
        let correlationId: String
        let streamId: String?
        let deviceId: String?
        let sessionId: String?
        let generation: UInt64?
        let codec: String?
        let format: String?
        let reason: String?
        let errorCode: String?
        let errorMessage: String?
        let retryable: Bool?
        let errorDetails: [ErrorDetail]?
        let gestureId: String?
        let gestureSequence: UInt64?
        let phase: String?
        let command: String?
        let clientSentAtMonotonicNanoseconds: UInt64?
        let serverReceivedAtMonotonicNanoseconds: UInt64?
        let serverSentAtMonotonicNanoseconds: UInt64?
        let statistics: Statistics?
    }

    @Test("stream.opened announces the codec the subscription carries (physical iPhone: hevc)")
    func openedAnnouncesSubscriptionCodec() async throws {
        let subscription = TestDaemonScreenStreamSubscription(codec: .hevc)
        let fixture = try Self.makeFixture(subscription: subscription)
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "stream-connection",
            selectedProtocolVersion: .current
        )

        let opened = try Self.textEvent(try #require(
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        ))
        #expect(opened.type == "stream.opened")
        #expect(opened.codec == ScreenStreamCodec.hevc.rawValue)
        #expect(opened.format == ScreenStreamFormat.avcc.rawValue)
        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A stream opened by an older Trail Mobile speaks that app's version")
    func olderVersionIsSpokenBack() async throws {
        let fixture = try Self.makeFixture(subscription: TestDaemonScreenStreamSubscription(codec: .h264))
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "stream-connection",
            selectedProtocolVersion: .minimum
        )
        let outbound = try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        guard case let .text(text, terminal: false) = try #require(outbound) else {
            Issue.record("Expected stream.opened")
            return
        }
        let opened = try JSONDecoder().decode(
            Components.Schemas.ScreenStreamOpenedEvent.self, from: Data(text.utf8)
        )
        #expect(opened.version.minor == 5)
        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("open, binary media, keyframe, ping, and close share one owned Runtime Session")
    func lifecycleAndMedia() async throws {
        let chunk = try Self.chunk(sequence: 1, payload: Data([0x01, 0x02, 0x03]))
        let subscription = TestDaemonScreenStreamSubscription(events: [.chunk(chunk)])
        let fixture = try Self.makeFixture(subscription: subscription)
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "stream-connection",
            selectedProtocolVersion: .current
        )

        let opened = try Self.textEvent(try #require(
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        ))
        #expect(opened.type == "stream.opened")
        #expect(opened.sequence == 1)
        #expect(opened.deviceId == fixture.device.deviceID.rawValue)
        #expect(opened.streamId != nil)
        #expect(opened.codec == ScreenStreamCodec.h264.rawValue)
        #expect(opened.format == ScreenStreamFormat.avcc.rawValue)
        await wire.markOpenedEventEnqueued()

        let media = try #require(try await wire.nextMedia())
        guard case let .binary(segments) = media else {
            Issue.record("Expected an encoded binary screen chunk")
            return
        }
        let decoded = try ScreenStreamWireCodec.decode(segments.materialized())
        #expect(decoded.kind == chunk.kind)
        #expect(decoded.codec == chunk.codec)
        #expect(decoded.format == chunk.format)
        #expect(decoded.epoch == chunk.epoch)
        #expect(decoded.sequence == chunk.sequence)
        #expect(
            decoded.capturedAtMonotonicNanoseconds
                == chunk.capturedAtMonotonicNanoseconds
        )
        #expect(decoded.geometry.pixelSize == chunk.geometry.pixelSize)
        #expect(decoded.payload == chunk.payload)

        let keyframe = try Self.textEvent(try #require(
            try await wire.receiveText(Self.controlText(
                type: "stream.requestKeyframe",
                requestID: "request-keyframe"
            ))
        ))
        #expect(keyframe.type == "stream.keyframeRequested")
        #expect(keyframe.correlationId == "request-keyframe")
        #expect(subscription.keyframeRequestCount == 1)

        let pong = try Self.textEvent(try #require(
            try await wire.receiveText(Self.controlText(
                type: "ping",
                requestID: "request-ping"
            ))
        ))
        #expect(pong.type == "stream.pong")
        #expect(pong.clientSentAtMonotonicNanoseconds == 42)
        #expect(pong.serverReceivedAtMonotonicNanoseconds == 100)
        #expect(pong.serverSentAtMonotonicNanoseconds == 100)
        #expect(fixture.clock.pendingSleeps == 0)

        let closedOutbound = try #require(try await wire.receiveText(Self.controlText(
            type: "stream.close",
            requestID: "request-close"
        )))
        #expect(closedOutbound.isTerminal)
        let closed = try Self.textEvent(closedOutbound)
        #expect(closed.type == "stream.closed")
        #expect(closed.reason == SessionHoldReleaseReason.clientRequest.rawValue)
        #expect(closed.generation == opened.generation)
        #expect(subscription.cancelCount == 1)
        #expect(await wire.disconnect() == nil)

        let session = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(session.refcount == 0)
        #expect(session.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A watch-only stream shows the holder's Session without a lease and refuses input")
    func watchOnlyStream() async throws {
        let subscription = TestDaemonScreenStreamSubscription(events: [])
        let fixture = try Self.makeFixture(subscription: subscription)
        let holder = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "holder-connection",
            selectedProtocolVersion: .current
        )
        let holderOpened = try Self.textEvent(try #require(
            try await holder.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        ))
        #expect(holderOpened.type == "stream.opened")

        let watcher = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "watcher-connection",
            selectedProtocolVersion: .current
        )
        let opened = try Self.textEvent(try #require(
            try await watcher.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue, watch: true))
        ))
        #expect(opened.type == "stream.opened")
        #expect(opened.sessionId == holderOpened.sessionId)
        #expect(opened.generation == holderOpened.generation)

        // The watcher is not an owner of the Session: only the holder's lease is there.
        let session = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(session.refcount == 1)
        #expect(session.owners.map(\.clientInstanceID) == ["daemon-stream-tests"])

        let pointer = try Self.pointerText(
            requestID: "watch-pointer",
            gestureID: "watch-gesture",
            sequence: 1,
            phase: .began,
            x: 0.5,
            y: 0.5
        )
        let rejected = try Self.textEvent(try #require(try await watcher.receiveText(pointer)))
        #expect(rejected.type == "stream.pointerRejected")
        #expect(rejected.errorCode == TrailErrorCode.inputUnsupported.rawValue)

        let pong = try Self.textEvent(try #require(
            try await watcher.receiveText(Self.controlText(type: "ping", requestID: "watch-ping"))
        ))
        #expect(pong.type == "stream.pong")

        let closed = try Self.textEvent(try #require(try await watcher.receiveText(Self.controlText(
            type: "stream.close",
            requestID: "watch-close"
        ))))
        #expect(closed.type == "stream.closed")
        let after = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(after.state == .ready)
        #expect(after.refcount == 1)

        _ = await holder.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("A watch waiting for a Session opens none and ends with the daemon's shutdown")
    func watchWaitingEndsWithShutdown() async throws {
        let subscription = TestDaemonScreenStreamSubscription(events: [])
        let fixture = try Self.makeFixture(subscription: subscription)
        let watcher = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "waiting-watcher",
            selectedProtocolVersion: .current
        )
        let deviceID = fixture.device.deviceID.rawValue
        let waiting = Task { try await watcher.receiveText(Self.openText(deviceID: deviceID, watch: true)) }

        _ = await (await fixture.application.beginShutdown()).value
        let outbound = try #require(try await waiting.value)
        let event = try Self.textEvent(outbound)
        #expect(event.type == "stream.error")
        #expect(await fixture.adapter.createCount() == 0)
    }

    @Test("Tags the companion panel's chunks")
    func companionChunksAreTagged() async throws {
        let lit = try Self.chunk(sequence: 1, payload: Data([0x01]))
        let companion = try Self.chunk(sequence: 1, payload: Data([0x02]))
        for (version, tagged) in [(ProtocolVersion.current, true)] {
            let subscription = TestDaemonScreenStreamSubscription(events: [
                .companion(companion),
                .chunk(lit),
            ])
            let fixture = try Self.makeFixture(subscription: subscription)
            let wire = try DaemonScreenStreamWireSession(
                application: fixture.application,
                connectionID: "stream-connection",
                selectedProtocolVersion: version
            )
            _ = try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
            await wire.markOpenedEventEnqueued()

            guard case let .binary(first) = try #require(try await wire.nextMedia()) else {
                Issue.record("Expected an encoded binary screen chunk")
                return
            }
            let decoded = try ScreenStreamWireCodec.decodeTagged(first.materialized())
            #expect(decoded.companion == tagged)
            #expect(decoded.chunk.payload == (tagged ? companion.payload : lit.payload))
            if tagged {
                guard case let .binary(second) = try #require(try await wire.nextMedia()) else {
                    Issue.record("Expected the lit panel's chunk")
                    return
                }
                #expect(try ScreenStreamWireCodec.decodeTagged(second.materialized()).companion == false)
            }
            _ = await wire.disconnect()
            _ = await (await fixture.application.beginShutdown()).value
        }
    }

    @Test("a pointer carrying several fingers reaches the Session with every finger")
    func multiFingerPointer() async throws {
        let pointerEvents = Mutex<[InteractivePointerEvent]>([])
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: FakeInputFixture(
                operation: { _ in
                    throw TrailError(code: .internal, message: "No finite action expected.")
                },
                interactivePointerOperation: { event in
                    pointerEvents.withLock { $0.append(event) }
                }
            ),
            visualSubscription: TestDaemonVisualObservationSubscription([
                try Self.visualSample(fill: 0, sequence: 1),
            ])
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "multi-finger-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        func send(_ sequence: UInt64, _ phase: Components.Schemas.ScreenStreamPointerPhase, _ x: Double) async throws -> String {
            let text = try Self.pointerFrameText(
                requestID: "multi-\(sequence)",
                gestureID: "gesture-multi",
                sequence: sequence,
                fingers: [(0, phase, x), (1, phase, 1 - x)]
            )
            return try Self.textEvent(try #require(try await wire.receiveText(text))).type
        }
        #expect(try await send(1, .began, 0.4) == "stream.pointerAccepted")
        #expect(try await send(2, .moved, 0.3) == "stream.pointerAccepted")
        #expect(try await send(3, .ended, 0.2) == "stream.pointerAccepted")
        let received = pointerEvents.withLock { $0 }
        #expect(received.map(\.fingerCount) == [2, 2, 2])
        #expect(received.map(\.phase) == [.began, .moved, .ended])
        #expect(received[1].points.map(\.x) == [0.3, 0.7])
        #expect(received[1].point == received[1].points[0])

        // A contact id outside 0...9 is refused, not clamped.
        let badID = try Self.pointerFrameText(
            requestID: "multi-bad",
            gestureID: "gesture-bad",
            sequence: 1,
            fingers: [(10, .began, 0.5)]
        )
        let rejected = try Self.textEvent(try #require(try await wire.receiveText(badID)))
        #expect(rejected.type == "stream.pointerRejected")

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("fingers enter and leave a live gesture one by one; an inconsistent frame is refused")
    func perFingerLifecycle() async throws {
        let pointerEvents = Mutex<[InteractivePointerEvent]>([])
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: FakeInputFixture(
                operation: { _ in
                    throw TrailError(code: .internal, message: "No finite action expected.")
                },
                interactivePointerOperation: { event in
                    pointerEvents.withLock { $0.append(event) }
                }
            ),
            visualSubscription: TestDaemonVisualObservationSubscription([
                try Self.visualSample(fill: 0, sequence: 1),
            ])
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "per-finger-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        var requestCount = 0
        func send(
            _ gesture: String,
            _ sequence: UInt64,
            _ fingers: [(id: Int32, phase: Components.Schemas.ScreenStreamPointerPhase, x: Double)]
        ) async throws -> String {
            requestCount += 1
            let text = try Self.pointerFrameText(
                requestID: "finger-\(requestCount)",
                gestureID: gesture,
                sequence: sequence,
                fingers: fingers
            )
            return try Self.textEvent(try #require(try await wire.receiveText(text))).type
        }
        let accepted = "stream.pointerAccepted"
        let rejected = "stream.pointerRejected"

        // One finger down, a second enters in the middle, the first lifts and the second goes on.
        #expect(try await send("g1", 1, [(0, .began, 0.2)]) == accepted)
        #expect(try await send("g1", 2, [(0, .moved, 0.25), (1, .began, 0.7)]) == accepted)
        #expect(try await send("g1", 3, [(0, .ended, 0.3), (1, .moved, 0.65)]) == accepted)
        #expect(try await send("g1", 4, [(1, .moved, 0.6)]) == accepted)
        #expect(try await send("g1", 5, [(1, .ended, 0.55)]) == accepted)
        let received = pointerEvents.withLock { $0 }
        #expect(received.map(\.fingerCount) == [1, 2, 2, 1, 1])
        #expect(received[2].contacts.map(\.phase) == [.ended, .moved])
        #expect(received[3].contacts.map(\.id) == [1])
        #expect(received[4].isFinal)

        // A new gesture reuses the freed ids. A frame that repeats `began` for a finger already
        // down is refused and ends the gesture (its fingers are cancelled).
        #expect(try await send("g2", 1, [(0, .began, 0.2), (1, .began, 0.8)]) == accepted)
        #expect(try await send("g2", 2, [(0, .began, 0.2), (1, .moved, 0.8)]) == rejected)
        let afterRepeat = pointerEvents.withLock { $0 }
        #expect(afterRepeat.last?.contacts.map(\.phase) == [.cancelled, .cancelled])
        #expect(afterRepeat.last?.sequence == 2)

        // `moved` for an id that is not down is refused.
        #expect(try await send("g3", 1, [(0, .began, 0.2)]) == accepted)
        #expect(try await send("g3", 2, [(0, .moved, 0.2), (4, .moved, 0.5)]) == rejected)

        // A frame must list every finger still down.
        #expect(try await send("g4", 1, [(0, .began, 0.2), (1, .began, 0.8)]) == accepted)
        #expect(try await send("g4", 2, [(1, .moved, 0.8)]) == rejected)

        // Sequence advances by exactly one.
        #expect(try await send("g5", 1, [(0, .began, 0.2)]) == accepted)
        #expect(try await send("g5", 3, [(0, .ended, 0.2)]) == rejected)

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("pointer lifecycle and atomic commands share the stream Session lease")
    func interactiveInputLifecycle() async throws {
        let pointerEvents = Mutex<[InteractivePointerEvent]>([])
        let commandEvents = Mutex<[String]>([])
        let visualSubscription = TestDaemonVisualObservationSubscription([
            try Self.visualSample(fill: 0, sequence: 1),
            try Self.visualSample(fill: 255, sequence: 2),
        ])
        let geometry = try Self.geometry()
        let result = try PlatformActionResult(
            resolution: InputResolution(
                method: .explicitPoint,
                point: NormalizedPoint(x: 0.25, y: 0.75),
                geometry: geometry
            ),
            resolutionNanoseconds: 1,
            dispatchNanoseconds: 2
        )
        let inputFixture = FakeInputFixture(
            operation: { action in
                commandEvents.withLock { events in
                    switch action {
                    case let .physical(.typeFocused(text)):
                        events.append("type:\(text)")
                    case .physical(.home):
                        events.append("home")
                    case let .physical(.back(bestEffort)):
                        events.append("back:\(bestEffort)")
                    case .physical(.appSwitcher):
                        events.append("appSwitcher")
                    case .physical(.shake):
                        events.append("shake")
                    default:
                        events.append("unexpected")
                    }
                }
                return result
            },
            interactivePointerOperation: { event in
                pointerEvents.withLock { $0.append(event) }
            }
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: inputFixture,
            visualSubscription: visualSubscription
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "interactive-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        let began = try Self.textEvent(try #require(try await wire.receiveText(
            Self.pointerText(
                requestID: "pointer-began",
                gestureID: "gesture-1",
                sequence: 1,
                phase: .began,
                x: 0.2,
                y: 0.3
            )
        )))
        #expect(began.type == "stream.pointerAccepted")
        #expect(began.gestureId == "gesture-1")
        #expect(began.gestureSequence == 1)
        #expect(began.phase == "began")
        let active = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(active.claims.map(\.kind) == [.interactiveInput])

        let moved = try Self.textEvent(try #require(try await wire.receiveText(
            Self.pointerText(
                requestID: "pointer-moved",
                gestureID: "gesture-1",
                sequence: 2,
                phase: .moved,
                x: 0.4,
                y: 0.5
            )
        )))
        #expect(moved.type == "stream.pointerAccepted")
        #expect(moved.gestureSequence == 2)

        let ended = try Self.textEvent(try #require(try await wire.receiveText(
            Self.pointerText(
                requestID: "pointer-ended",
                gestureID: "gesture-1",
                sequence: 3,
                phase: .ended,
                x: 0.6,
                y: 0.7
            )
        )))
        #expect(ended.type == "stream.pointerAccepted")
        #expect(ended.phase == "ended")
        let released = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(released.claims.isEmpty)

        for (requestID, command, text) in [
            ("command-type", Components.Schemas.ScreenStreamCommandKind._type, "hello"),
            ("command-home", Components.Schemas.ScreenStreamCommandKind.home, nil),
            ("command-back", Components.Schemas.ScreenStreamCommandKind.back, nil),
            ("command-app-switcher", Components.Schemas.ScreenStreamCommandKind.appSwitcher, nil),
            ("command-shake", Components.Schemas.ScreenStreamCommandKind.shake, nil),
        ] {
            let accepted = try Self.textEvent(try #require(try await wire.receiveText(
                Self.commandText(requestID: requestID, command: command, textValue: text)
            )))
            #expect(accepted.type == "stream.commandAccepted")
            #expect(accepted.command == command.rawValue)
        }

        #expect(pointerEvents.withLock { $0.map(\.phase) } == [.began, .moved, .ended])
        #expect(pointerEvents.withLock { $0.map(\.sequence) } == [1, 2, 3])
        #expect(commandEvents.withLock { $0 } == [
            "type:hello", "home", "back:true", "appSwitcher", "shake",
        ])
        #expect(visualSubscription.cancelCount == 1)
        #expect(await fixture.adapter.recordedEvents().filter { $0.stage == .visual }.count == 1)

        _ = await wire.disconnect()
        let terminal = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(terminal.refcount == 0)
        #expect(terminal.owners.isEmpty)
        #expect(terminal.claims.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Sends another stream's pointer as stream.touch; the sender gets none")
    func touchesReachOtherStreams() async throws {
        let geometry = try Self.geometry()
        let result = try PlatformActionResult(
            resolution: InputResolution(method: .explicitPoint, point: NormalizedPoint(x: 0.5, y: 0.5), geometry: geometry),
            resolutionNanoseconds: 1,
            dispatchNanoseconds: 2
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: FakeInputFixture(operation: { _ in result }, interactivePointerOperation: { _ in })
        )
        let deviceID = fixture.device.deviceID.rawValue
        func open(_ wire: DaemonScreenStreamWireSession, instance: String) async throws {
            _ = try #require(try await wire.receiveText(Self.text(Components.Schemas.ScreenStreamOpen(
                _type: .stream_open,
                requestId: "open-\(instance)",
                deviceId: deviceID,
                clientKind: .test,
                clientInstanceId: instance
            ))))
            await wire.markOpenedEventEnqueued()
        }
        let watcher = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "touch-watcher",
            selectedProtocolVersion: .current
        )
        let sender = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "touch-sender",
            selectedProtocolVersion: .current,
            clientName: "Trail · lane"
        )
        try await open(watcher, instance: "watcher")
        try await open(sender, instance: "sender")
        let watching = try #require(await watcher.touches())
        let sending = try #require(await sender.touches())

        _ = try #require(try await sender.receiveText(Self.pointerText(
            requestID: "pointer-began",
            gestureID: "gesture-touch",
            sequence: 1,
            phase: .began,
            x: 0.2,
            y: 0.3
        )))
        _ = try #require(try await sender.receiveText(Self.pointerText(
            requestID: "pointer-ended",
            gestureID: "gesture-touch",
            sequence: 2,
            phase: .ended,
            x: 0.2,
            y: 0.3
        )))

        var iterator = watching.makeAsyncIterator()
        var events: [[String: Any]] = []
        for _ in 0 ..< 2 {
            let touch = try #require(await iterator.next())
            guard case let .text(text, terminal) = try #require(try await watcher.touchMessage(touch)) else {
                Issue.record("Expected a textual stream.touch")
                return
            }
            #expect(!terminal)
            events.append(try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]))
        }
        #expect(events.map { $0["type"] as? String } == ["stream.touch", "stream.touch"])
        #expect(events.map { $0["kind"] as? String } == ["pointer", "pointer"])
        // One frame a stream.touch, every finger a contact with its own phase; no path, no phase.
        #expect(events.map { ($0["contacts"] as? [[String: Any]])?.compactMap { $0["phase"] as? String } } == [["began"], ["ended"]])
        #expect(events.allSatisfy { $0["phase"] == nil && ($0["points"] as? [Any])?.isEmpty == true })
        #expect(events.map { $0["touchId"] as? String } == ["gesture-touch", "gesture-touch"])
        #expect(events.allSatisfy { $0["durationMs"] == nil && $0["deviceId"] as? String == deviceID })
        // The sender's client, with the name its upgrade carried.
        let author = try #require(events.first?["author"] as? [String: Any])
        #expect(author["kind"] as? String == "test")
        #expect(author["instanceId"] as? String == "sender")
        #expect(author["name"] as? String == "Trail · lane")
        let contacts = try #require(events.first?["contacts"] as? [[String: Any]])
        #expect(contacts.first?["id"] as? Int == 0)
        let contactPoint = try #require(contacts.first?["point"] as? [String: Any])
        #expect(contactPoint["x"] as? Double == 0.2)
        #expect(contactPoint["y"] as? Double == 0.3)

        _ = await sender.disconnect()
        _ = await watcher.disconnect()
        // Closing the streams ends their touches: the writer waiting on them returns.
        var sent: [ScreenTouchEvent] = []
        for await touch in sending { sent.append(touch) }
        #expect(sent.isEmpty)
        #expect(await iterator.next() == nil)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("a new gesture supersedes one its client abandoned instead of holding the claim")
    func abandonedGestureIsSuperseded() async throws {
        let pointerEvents = Mutex<[InteractivePointerEvent]>([])
        let geometry = try Self.geometry()
        let inputFixture = FakeInputFixture(
            operation: { _ in
                try PlatformActionResult(
                    resolution: InputResolution(
                        method: .explicitPoint,
                        point: NormalizedPoint(x: 0.5, y: 0.5),
                        geometry: geometry
                    ),
                    resolutionNanoseconds: 1,
                    dispatchNanoseconds: 1
                )
            },
            interactivePointerOperation: { event in
                pointerEvents.withLock { $0.append(event) }
            }
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: inputFixture
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "abandoned-gesture-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        for (requestID, gestureID) in [("began-1", "gesture-1"), ("began-2", "gesture-2")] {
            let began = try Self.textEvent(try #require(try await wire.receiveText(
                Self.pointerText(
                    requestID: requestID,
                    gestureID: gestureID,
                    sequence: 1,
                    phase: .began,
                    x: 0.2,
                    y: 0.3
                )
            )))
            #expect(began.type == "stream.pointerAccepted")
            #expect(began.gestureId == gestureID)
        }
        let session = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(session.claims.map(\.kind) == [.interactiveInput])
        #expect(pointerEvents.withLock { $0.map(\.gestureID) } == ["gesture-1", "gesture-1", "gesture-2"])
        #expect(pointerEvents.withLock { $0.map(\.phase) } == [.began, .cancelled, .began])

        // A refused out-of-order phase ends the held gesture: the client has dropped it.
        let stale = try Self.textEvent(try #require(try await wire.receiveText(
            Self.pointerText(
                requestID: "moved-stale",
                gestureID: "gesture-2",
                sequence: 5,
                phase: .moved,
                x: 0.4,
                y: 0.5
            )
        )))
        #expect(stale.type != "stream.pointerAccepted")
        let afterStale = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(afterStale.claims.isEmpty)

        // A command between gestures ends one whose end never arrived.
        _ = try #require(try await wire.receiveText(
            Self.pointerText(
                requestID: "began-3",
                gestureID: "gesture-3",
                sequence: 1,
                phase: .began,
                x: 0.2,
                y: 0.3
            )
        ))
        let home = try Self.textEvent(try #require(try await wire.receiveText(
            Self.commandText(
                requestID: "command-home",
                command: Components.Schemas.ScreenStreamCommandKind.home,
                textValue: nil
            )
        )))
        #expect(home.type == "stream.commandAccepted")
        let afterCommand = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(afterCommand.claims.isEmpty)
        #expect(pointerEvents.withLock { $0.suffix(2).map(\.phase) } == [.began, .cancelled])

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Hinge and orientation commands drive the Session fold; invalid ones are rejected")
    func foldDriveCommands() async throws {
        let geometry = try Self.geometry()
        let inputFixture = FakeInputFixture(
            operation: { _ in
                try PlatformActionResult(
                    resolution: InputResolution(
                        method: .explicitPoint,
                        point: NormalizedPoint(x: 0.5, y: 0.5),
                        geometry: geometry
                    ),
                    resolutionNanoseconds: 1,
                    dispatchNanoseconds: 1
                )
            },
            interactivePointerOperation: { _ in }
        )
        let foldFixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .unfolded, hingeAngleDegrees: 180, displayIdentifier: 3, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { _, current in current }
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: inputFixture,
            foldFixture: foldFixture
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "fold-drive-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        let hinge = try Self.textEvent(try #require(try await wire.receiveText(
            Self.commandText(requestID: "drive-hinge", command: .hinge, textValue: nil, degrees: 135)
        )))
        #expect(hinge.type == "stream.commandAccepted")
        #expect(hinge.command == "hinge")
        let turn = try Self.textEvent(try #require(try await wire.receiveText(
            Self.commandText(
                requestID: "drive-orientation",
                command: .orientation,
                textValue: nil,
                orientation: .landscapeLeft
            )
        )))
        #expect(turn.type == "stream.commandAccepted")
        #expect(foldFixture.drives == [.hinge(degrees: 135)])
        #expect(foldFixture.turns == [.landscapeLeft])

        // A hinge without an angle, an angle on another command, or a value out of range never
        // reaches the device.
        for (requestID, command, degrees, orientation) in [
            ("missing-degrees", Components.Schemas.ScreenStreamCommandKind.hinge, Double?.none,
             Components.Schemas.DevicePhysicalOrientation?.none),
            ("degrees-on-home", .home, 90, nil),
            ("out-of-range", .hinge, 200, nil),
            ("face-up", .orientation, nil, .faceUp),
        ] {
            let outbound = try #require(try await wire.receiveText(Self.commandText(
                requestID: requestID,
                command: command,
                textValue: nil,
                degrees: degrees,
                orientation: orientation
            )))
            let event = try Self.textEvent(outbound)
            #expect(event.type != "stream.commandAccepted", "\(requestID) must be rejected")
            if !outbound.isTerminal, event.type == "stream.commandRejected" {
                #expect(event.errorCode == TrailErrorCode.invalidArgument.rawValue)
            }
            if outbound.isTerminal { break }
        }
        #expect(foldFixture.drives.count == 1)
        #expect(foldFixture.turns.count == 1)
        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    // Android's Back is the system key: it is dispatched at once, never held behind a visual
    // baseline (a host screenshot per sample on Android) nor failed on a change sampling missed.
    @Test("Android Back dispatches the system Back key without a visual wait")
    func androidBackDispatchesSystemKey() async throws {
        let commandEvents = Mutex<[String]>([])
        let visualSubscription = TestDaemonVisualObservationSubscription([
            try Self.visualSample(fill: 0, sequence: 1),
            try Self.visualSample(fill: 255, sequence: 2),
        ])
        let result = PlatformActionResult(
            resolution: InputResolution(method: .explicitPoint),
            resolutionNanoseconds: 1,
            dispatchNanoseconds: 2
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: FakeInputFixture(operation: { action in
                commandEvents.withLock { events in
                    if case let .physical(.back(bestEffort)) = action {
                        events.append("back:\(bestEffort)")
                    } else {
                        events.append("unexpected")
                    }
                }
                return result
            }),
            visualSubscription: visualSubscription,
            namespace: .androidEmulator,
            platform: .android,
            environment: .emulator
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "android-back-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        let accepted = try Self.textEvent(try #require(try await wire.receiveText(
            Self.commandText(
                requestID: "android-command-back",
                command: .back,
                textValue: nil
            )
        )))

        #expect(accepted.type == "stream.commandAccepted")
        #expect(accepted.command == Components.Schemas.ScreenStreamCommandKind.back.rawValue)
        #expect(commandEvents.withLock { $0 } == ["back:false"])
        #expect(visualSubscription.cancelCount == 0)

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("iOS Back is rejected when the best-effort gesture produces no visual change")
    func iOSBackRequiresObservedVisualChange() async throws {
        let commandEvents = Mutex<[String]>([])
        let visualSubscription = TestDaemonVisualObservationSubscription([
            try Self.visualSample(fill: 0, sequence: 1),
            try Self.visualSample(fill: 0, sequence: 2),
        ])
        let result = PlatformActionResult(
            resolution: InputResolution(method: .explicitPoint),
            resolutionNanoseconds: 1,
            dispatchNanoseconds: 2
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(),
            inputFixture: FakeInputFixture(operation: { action in
                commandEvents.withLock { events in
                    if case let .physical(.back(bestEffort)) = action {
                        events.append("back:\(bestEffort)")
                    }
                }
                return result
            }),
            visualSubscription: visualSubscription
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "ios-back-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        let inputBarrier = await fixture.adapter.barrier(for: .input)
        let response = Task {
            try await wire.receiveText(Self.commandText(
                requestID: "ios-command-back-no-change",
                command: .back,
                textValue: nil
            ))
        }
        await inputBarrier.waitForArrivals(1)
        await fixture.clock.waitForPendingSleeps(1)
        fixture.clock.advance(by: 10_000_000_000)
        let rejected = try Self.textEvent(try #require(try await response.value))

        #expect(rejected.type == "stream.commandRejected")
        #expect(rejected.command == Components.Schemas.ScreenStreamCommandKind.back.rawValue)
        #expect(rejected.errorCode == TrailErrorCode.timeout.rawValue)
        #expect(commandEvents.withLock { $0 } == ["back:true"])
        #expect(visualSubscription.cancelCount == 1)

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("opened is enqueued before configuration and the first IDR")
    func openedPrecedesMedia() async throws {
        let configuration = try Self.chunk(
            kind: .configuration,
            sequence: 1,
            payload: Data([0x01])
        )
        let keyframe = try Self.chunk(
            kind: .keyframe,
            sequence: 2,
            payload: Data([0x02])
        )
        let subscription = TestDaemonScreenStreamSubscription(
            events: [.chunk(configuration), .chunk(keyframe)]
        )
        let fixture = try Self.makeFixture(subscription: subscription)
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "ordered-stream",
            selectedProtocolVersion: .current
        )
        let mailbox = DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>(
            capacity: 1,
            maximumBufferedBytes: ScreenStreamLimits.maximumPayloadBytes,
            byteCount: { message in
                switch message {
                case let .text(text, _): text.utf8.count
                case let .binary(segments): segments.byteCount
                case let .binarySynchronizationPoint(configuration, keyframe):
                    configuration.byteCount + keyframe.byteCount
                }
            }
        )
        let firstMedia = Task { try await wire.nextMedia() }

        let opened = try #require(
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        )
        #expect(await mailbox.send(opened))
        let first = try #require(await mailbox.next())
        #expect(try Self.textEvent(first).type == "stream.opened")
        await wire.markOpenedEventEnqueued()
        let synchronizationPoint = try #require(try await firstMedia.value)
        #expect(await mailbox.send(synchronizationPoint))
        await mailbox.didWrite()

        let second = try #require(await mailbox.next())
        await mailbox.didWrite()
        guard case let .binarySynchronizationPoint(
            configurationSegments,
            keyframeSegments
        ) = second
        else {
            Issue.record("Expected one atomic configuration + IDR outbound admission")
            return
        }
        #expect(
            try ScreenStreamWireCodec.decode(configurationSegments.materialized()).kind
                == .configuration
        )
        #expect(
            try ScreenStreamWireCodec.decode(keyframeSegments.materialized()).kind == .keyframe
        )

        _ = await wire.disconnect()
        await mailbox.finish()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("daemon shutdown cancels the stream and releases its long Session exactly once")
    func shutdownIsSymmetric() async throws {
        let subscription = TestDaemonScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "shutdown-stream",
            selectedProtocolVersion: .current
        )
        _ = try #require(
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        )

        _ = await (await fixture.application.beginShutdown()).value
        #expect(subscription.cancelCount == 1)
        let release = try #require(await wire.cancel())
        #expect(release.reason == .daemonShutdown)
        #expect(subscription.cancelCount == 1)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("peer disconnect during stream bootstrap releases the late Session exactly once")
    func disconnectDuringOpenIsSymmetric() async throws {
        let subscription = TestDaemonScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let streamBarrier = await fixture.adapter.barrier(for: .stream)
        await streamBarrier.close()
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "disconnecting-open",
            selectedProtocolVersion: .current
        )
        let openText = try Self.openText(deviceID: fixture.device.deviceID.rawValue)

        let opening = Task { try await wire.receiveText(openText) }
        await streamBarrier.waitForArrivals(1)
        #expect(await wire.disconnect() == nil)
        await streamBarrier.open()

        #expect(try await opening.value == nil)
        #expect(subscription.cancelCount == 1)
        // Releasing the stream lease preserves the Runtime's intentionally warm physical
        // Session; ownership, rather than adapter residency, is the leak boundary here.
        #expect((await fixture.adapter.activeSessionCount()) == 1)
        let session = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(session.refcount == 0)
        #expect(session.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("identified opening closes immediately and emits an active error while ping is suspended")
    func overloadDuringIdentifiedOpeningPreservesIdentity() async throws {
        let subscription = TestDaemonScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        _ = try await fixture.application.probeSession(
            deviceID: fixture.device.deviceID,
            owner: try SessionOwnerRequest(
                clientKind: .test,
                clientInstanceID: "daemon-stream-tests",
                operation: "screen.stream.ping-barrier-prime",
                correlationID: "prime-identified-opening"
            )
        )
        let pingBarrier = await fixture.adapter.barrier(for: .ping)
        let streamBarrier = await fixture.adapter.barrier(for: .stream)
        await streamBarrier.close()
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "identified-opening-overload",
            selectedProtocolVersion: .current
        )

        let opening = Task {
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        }
        await streamBarrier.waitForArrivals(1)
        await pingBarrier.close()
        await streamBarrier.open()
        // The priming probe contributes readiness + operation pings, and reacquiring the warm
        // Session contributes a third. The fourth is `opened.ping()` after openingIdentified.
        await pingBarrier.waitForArrivals(4)

        let terminal = try Self.textEvent(try #require(try await wire.controlsOverloaded()))
        #expect(terminal.type == "stream.error")
        #expect(terminal.streamId != nil)
        #expect(terminal.deviceId == fixture.device.deviceID.rawValue)
        #expect(terminal.sessionId != nil)
        #expect(terminal.generation == 1)
        #expect(terminal.reason == SessionHoldReleaseReason.invalidated.rawValue)
        #expect(subscription.cancelCount == 1)

        await pingBarrier.open()
        #expect(try await opening.value == nil)
        #expect(subscription.cancelCount == 1)
        let snapshot = try #require(try await fixture.application.sessionSnapshots().first)
        #expect(snapshot.refcount == 0)
        #expect(snapshot.owners.isEmpty)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("daemon shutdown supervises a cancellation-insensitive stream bootstrap")
    func shutdownDuringOpenWaitsForLateCleanup() async throws {
        let subscription = TestDaemonScreenStreamSubscription()
        let fixture = try Self.makeFixture(subscription: subscription)
        let streamBarrier = await fixture.adapter.barrier(for: .stream)
        await streamBarrier.close()
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "shutdown-opening-stream",
            selectedProtocolVersion: .current
        )
        let openText = try Self.openText(deviceID: fixture.device.deviceID.rawValue)

        let opening = Task { try await wire.receiveText(openText) }
        await streamBarrier.waitForArrivals(1)
        let shutdown = await fixture.application.beginShutdown()
        #expect(!(await fixture.adapter.recordedEvents()).contains { $0.stage == .adapterShutdown })

        await streamBarrier.open()
        let terminal = try Self.textEvent(try #require(try await opening.value))
        #expect(terminal.type == "stream.error")
        _ = await shutdown.value
        #expect(subscription.cancelCount == 1)
        #expect((await fixture.adapter.activeSessionCount()) == 0)
    }

    @Test("invalid first message, client binary, and text limit fail closed")
    func invalidControlsFailClosed() async throws {
        let fixture = try Self.makeFixture(subscription: TestDaemonScreenStreamSubscription())

        let wrongFirst = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "wrong-first",
            selectedProtocolVersion: .current
        )
        let firstError = try Self.textEvent(try #require(
            try await wrongFirst.receiveText(Self.controlText(
                type: "ping",
                requestID: "wrong-first"
            ))
        ))
        #expect(firstError.type == "stream.error")
        #expect(firstError.errorCode == TrailErrorCode.invalidArgument.rawValue)
        #expect(await wrongFirst.closeDisposition() == .protocolError)

        let binary = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "client-binary",
            selectedProtocolVersion: .current
        )
        let binaryError = try Self.textEvent(try #require(try await binary.receiveBinary()))
        #expect(binaryError.errorCode == TrailErrorCode.invalidArgument.rawValue)
        #expect(await binary.closeDisposition() == .protocolError)

        let limited = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "limited",
            selectedProtocolVersion: .current,
            maxMessageBytes: 8
        )
        let sizeError = try Self.textEvent(try #require(
            try await limited.receiveText(String(repeating: "x", count: 9))
        ))
        #expect(sizeError.errorCode == TrailErrorCode.invalidArgument.rawValue)
        #expect(await limited.closeDisposition() == .messageTooLarge)

        let unknownField = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "unknown-open-field",
            selectedProtocolVersion: .current
        )
        let extraFieldError = try Self.textEvent(try #require(
            try await unknownField.receiveText(
                #"{"type":"stream.open","requestId":"extra","deviceId":"\#(fixture.device.deviceID.rawValue)","clientKind":"test","clientInstanceId":"tests","extra":true}"#
            )
        ))
        #expect(extraFieldError.type == "stream.error")
        #expect(extraFieldError.streamId == nil)
        #expect(extraFieldError.deviceId == nil)
        #expect(extraFieldError.sessionId == nil)
        #expect(extraFieldError.generation == nil)

        let emptyRequestID = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "empty-request-id",
            selectedProtocolVersion: .current
        )
        let boundedError = try Self.textEvent(try #require(
            try await emptyRequestID.receiveText(
                #"{"type":"stream.open","requestId":"","deviceId":"\#(fixture.device.deviceID.rawValue)","clientKind":"test","clientInstanceId":"tests"}"#
            )
        ))
        #expect(boundedError.errorCode == TrailErrorCode.invalidArgument.rawValue)
        #expect(boundedError.sequence == 1)

        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("control flood is a non-retryable policy violation")
    func controlFloodIsPolicyViolation() async throws {
        let fixture = try Self.makeFixture(subscription: TestDaemonScreenStreamSubscription())
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "control-flood",
            selectedProtocolVersion: .current
        )

        let terminal = try Self.textEvent(try #require(try await wire.controlsOverloaded()))
        #expect(terminal.type == "stream.error")
        #expect(terminal.retryable == false)
        #expect(terminal.streamId == nil)
        #expect(terminal.deviceId == nil)
        #expect(terminal.sessionId == nil)
        #expect(terminal.generation == nil)
        #expect(await wire.closeDisposition() == .policyViolation)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("post-open errors preserve fenced stream and Session identity")
    func postOpenErrorPreservesIdentity() async throws {
        let fixture = try Self.makeFixture(subscription: TestDaemonScreenStreamSubscription())
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "identified-error",
            selectedProtocolVersion: .current
        )
        let opened = try Self.textEvent(try #require(
            try await wire.receiveText(Self.openText(deviceID: fixture.device.deviceID.rawValue))
        ))

        let failed = try Self.textEvent(try #require(try await wire.receiveText(
            #"{"type":"ping","requestId":"request-invalid","clientSentAtMonotonicNanoseconds":42,"extra":true}"#
        )))
        #expect(failed.type == "stream.error")
        #expect(failed.streamId == opened.streamId)
        #expect(failed.deviceId == opened.deviceId)
        #expect(failed.sessionId == opened.sessionId)
        #expect(failed.generation == opened.generation)
        #expect(failed.reason == SessionHoldReleaseReason.invalidated.rawValue)
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("Terminal errors carry the allowlisted details")
    func terminalErrorCarriesDetails() async throws {
        let error = TrailError(
            code: .capabilityUnavailable,
            message: "The Android Emulator was not started by Trail.",
            details: [
                .init(key: "reason", value: "emulator_control_token_unavailable"),
                .init(key: "token", value: "never-leaves-the-daemon"),
            ]
        )
        for (minor, expected) in [
            (UInt16(1), [TextEvent.ErrorDetail(key: "reason", value: "emulator_control_token_unavailable")]),
        ] {
            let fixture = try Self.makeFixture(subscription: TestDaemonScreenStreamSubscription(
                terminal: .producerFailure(error)
            ))
            let wire = try DaemonScreenStreamWireSession(
                application: fixture.application,
                connectionID: "details-\(minor)",
                selectedProtocolVersion: .current
            )
            _ = try #require(try await wire.receiveText(
                Self.openText(deviceID: fixture.device.deviceID.rawValue)
            ))
            await wire.markOpenedEventEnqueued()
            let terminal = try await Self.consumeTerminal(from: wire)
            #expect(terminal.errorCode == TrailErrorCode.capabilityUnavailable.rawValue)
            #expect(terminal.errorDetails == expected)
            _ = await (await fixture.application.beginShutdown()).value
        }
    }

    @Test("producer and subscriber terminals keep causal disposition even with the same error code")
    func typedMediaTerminalDispositionIsCausal() async throws {
        let error = TrailError(
            code: .timeout,
            message: "The test stream terminal timed out.",
            retryable: true
        )

        let producerSubscription = TestDaemonScreenStreamSubscription(
            terminal: .producerFailure(error)
        )
        let producerFixture = try Self.makeFixture(subscription: producerSubscription)
        let producerWire = try DaemonScreenStreamWireSession(
            application: producerFixture.application,
            connectionID: "producer-terminal",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await producerWire.receiveText(
            Self.openText(deviceID: producerFixture.device.deviceID.rawValue)
        ))
        await producerWire.markOpenedEventEnqueued()
        let producerTerminal = try await Self.consumeTerminal(from: producerWire)
        #expect(producerTerminal.errorCode == TrailErrorCode.timeout.rawValue)
        #expect(await producerWire.closeDisposition() == .unexpectedServerError)

        let subscriberSubscription = TestDaemonScreenStreamSubscription(
            terminal: .subscriberFailure(error)
        )
        let subscriberFixture = try Self.makeFixture(subscription: subscriberSubscription)
        let subscriberWire = try DaemonScreenStreamWireSession(
            application: subscriberFixture.application,
            connectionID: "subscriber-terminal",
            selectedProtocolVersion: .current
        )
        _ = try #require(try await subscriberWire.receiveText(
            Self.openText(deviceID: subscriberFixture.device.deviceID.rawValue)
        ))
        await subscriberWire.markOpenedEventEnqueued()
        let subscriberTerminal = try await Self.consumeTerminal(from: subscriberWire)
        #expect(subscriberTerminal.errorCode == TrailErrorCode.timeout.rawValue)
        #expect(await subscriberWire.closeDisposition() == .policyViolation)
        #expect((await subscriberFixture.adapter.activeSessionCount()) == 1)

        _ = await (await producerFixture.application.beginShutdown()).value
        _ = await (await subscriberFixture.application.beginShutdown()).value
    }

    @Test("WebSocket logger never enables payload-bearing frame traces")
    func webSocketLoggerDisablesTrace() {
        var logger = Logger(label: "screen-stream-trace-test")
        logger.logLevel = .trace
        #expect(daemonWebSocketSafeLogger(logger).logLevel == .debug)
    }

    @Test("a producer at the one-element bound waits for the writer instead of losing the connection")
    func mailboxBound() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            byteCount: { _ in 1 }
        )
        #expect(await mailbox.send(1))
        // A burst: the second element arrives while the first is still buffered.
        let burst = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }

        #expect(await mailbox.next() == 1)
        #expect(await burst.value)
        await mailbox.didWrite()
        #expect(await mailbox.next() == 2)
        await mailbox.didWrite()
        await mailbox.finish()
        #expect(await mailbox.next() == nil)
    }

    @Test("waiting producers are bounded and released by an abort")
    func mailboxWaitersAreBoundedAndReleased() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            byteCount: { _ in 1 },
            maximumWaitingSenders: 1
        )
        #expect(await mailbox.send(1))
        let waiting = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }
        // One more than the bound is refused at once.
        #expect(!(await mailbox.send(3)))

        await mailbox.abort()
        #expect(!(await waiting.value))
    }

    @Test("an oversized element never enters the buffer: it waits for the writer")
    func oversizedBufferedElement() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            maximumElementBytes: 2,
            byteCount: { $0 }
        )
        // Too large for the buffer: it waits for the writer itself, and finishing refuses it.
        let oversized = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }
        await mailbox.finish()
        #expect(!(await oversized.value))
        #expect(await mailbox.next() == nil)
    }

    @Test("a client that stops reading never makes the mailbox hold more than its byte bound", .timeLimit(.minutes(1)))
    func stalledReaderKeepsMailboxWithinByteBound() async {
        let bound = 100
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 4,
            maximumBufferedBytes: bound,
            maximumElementBytes: 4 * bound,
            byteCount: { $0 },
            maximumWaitingSenders: 2
        )
        // The writer is stuck on a write the slow client never accepts.
        #expect(await mailbox.send(60))
        #expect(await mailbox.next() == 60)

        // Deltas fill the buffer up to its byte bound; the next ones wait for room.
        #expect(await mailbox.send(40))
        #expect(await mailbox.send(50))
        let waitingDelta = Task { await mailbox.send(60) }
        let waitingKeyframe = Task { await mailbox.send(300) }
        while await mailbox.statisticsSnapshot().pendingSendCount < 2 { await Task.yield() }
        // Producers beyond the waiting bound are refused instead of queued.
        #expect(!(await mailbox.send(70)))

        let stalled = await mailbox.statisticsSnapshot()
        #expect(stalled.bufferedByteCount <= UInt64(bound))
        #expect(stalled.bufferedElementCount == 2)

        // Reading both buffered deltas frees enough room for the waiting delta.
        await mailbox.didWrite()
        var delivered: [Int] = []
        while delivered.count < 4 {
            guard let element = await mailbox.next() else { break }
            delivered.append(element)
            if delivered.count == 2 {
                // Wait for the delta to enter the buffer before next() can park the writer
                // and let the oversized keyframe go straight to it.
                #expect(await waitingDelta.value)
            }
            let snapshot = await mailbox.statisticsSnapshot()
            #expect(snapshot.bufferedByteCount <= UInt64(bound))
            await mailbox.didWrite()
        }
        #expect(delivered == [40, 50, 60, 300])
        #expect(await waitingKeyframe.value)
        await mailbox.finish()
        #expect(await mailbox.next() == nil)
    }

    @Test("an oversized element behind a queued delta is delivered once the writer parks", .timeLimit(.minutes(1)))
    func oversizedElementBehindQueuedElement() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            maximumElementBytes: 2,
            byteCount: { $0 }
        )
        #expect(await mailbox.send(1))
        let oversized = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }

        // The writer takes the queued delta: the oversized element keeps waiting.
        #expect(await mailbox.next() == 1)
        for _ in 0 ..< 20 { await Task.yield() }
        #expect(await mailbox.statisticsSnapshot().pendingSendCount == 1)
        await mailbox.didWrite()

        // The writer parks: the oversized element is handed over directly.
        #expect(await mailbox.next() == 2)
        #expect(await oversized.value)
        await mailbox.didWrite()
        await mailbox.finish()
        #expect(await mailbox.next() == nil)
    }

    @Test("finishing releases an oversized waiter that outlived a queued delta", .timeLimit(.minutes(1)))
    func finishReleasesOversizedWaiterAfterDequeue() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            maximumElementBytes: 2,
            byteCount: { $0 }
        )
        #expect(await mailbox.send(1))
        let oversized = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }
        #expect(await mailbox.next() == 1)
        await mailbox.didWrite()
        await mailbox.finish()
        #expect(!(await oversized.value))
    }

    @Test("the waiter bound still holds while an oversized element waits", .timeLimit(.minutes(1)))
    func waiterBoundHoldsWithOversizedWaiter() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            maximumElementBytes: 2,
            byteCount: { $0 },
            maximumWaitingSenders: 1
        )
        #expect(await mailbox.send(1))
        let oversized = Task { await mailbox.send(2) }
        while await mailbox.statisticsSnapshot().pendingSendCount == 0 { await Task.yield() }
        #expect(!(await mailbox.send(1)))
        await mailbox.abort()
        #expect(!(await oversized.value))
    }

    @Test("transport statistics are bounded snapshots of queue and acknowledged writes")
    func transportStatisticsSnapshot() async throws {
        let clock = FakeRuntimeClock(now: 10)
        let mailbox = DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>(
            capacity: 1,
            maximumBufferedBytes: 1_024,
            byteCount: { message in
                switch message {
                case let .text(text, _): text.utf8.count
                case let .binary(segments): segments.byteCount
                case let .binarySynchronizationPoint(configuration, keyframe):
                    configuration.byteCount + keyframe.byteCount
                }
            },
            mediaCount: { message in
                switch message {
                case .text: 0
                case .binary: 1
                case .binarySynchronizationPoint: 2
                }
            },
            clock: clock
        )
        await mailbox.setActiveStreamTaskCount(4)
        let segments = try ScreenStreamWireCodec.encodeSegments(
            Self.chunk(sequence: 1, payload: Data([0x01, 0x02]))
        )
        #expect(await mailbox.send(.binary(segments)))
        clock.advance(by: 5)
        _ = try #require(await mailbox.next())
        clock.advance(by: 7)
        await mailbox.didWrite()

        let snapshot = await mailbox.statisticsSnapshot()
        #expect(snapshot.writtenMediaCount == 1)
        #expect(snapshot.writtenMediaByteCount == UInt64(segments.byteCount))
        #expect(snapshot.bufferedElementCount == 0)
        #expect(snapshot.bufferedByteCount == 0)
        #expect(snapshot.writeInFlightCount == 0)
        #expect(snapshot.pendingSendCount == 0)
        #expect(snapshot.activeStreamTaskCount == 4)
        #expect(snapshot.queueNanoseconds.sampleCount == 1)
        #expect(snapshot.queueNanoseconds.cumulativeBucketCounts.count == 15)
        #expect(snapshot.writeNanoseconds.sampleCount == 1)
        #expect(snapshot.writeNanoseconds.cumulativeBucketCounts.count == 15)
    }

    @Test("statistics keep upstream cadence and enrich only the current transport snapshot")
    func nestedStatisticsMapping() async throws {
        let histogram = try ScreenStreamDurationHistogram(
            sampleCount: 1,
            totalNanoseconds: 5,
            maximumNanoseconds: 5,
            cumulativeBucketCounts: Array(repeating: 1, count: 15)
        )
        let statistics = ScreenStreamStatistics(
            sampledAtMonotonicNanoseconds: 321,
            epoch: try .init(rawValue: 3),
            producer: .init(
                capturedFrameCount: 11,
                coalescedFrameCount: 2,
                producerDroppedFrameCount: 1,
                encodedFrameCount: 8,
                keyframeCount: 3,
                encodedByteCount: 4_096,
                stablePixelCopyCount: 8,
                stablePixelCopiedByteCount: 8_192,
                encodedPayloadMaterializationCount: 8,
                encodedPayloadMaterializedByteCount: 4_096,
                activeSourceCount: 1,
                activeEncoderCount: 1,
                activeSubscriberCount: 1,
                registeredFramebufferCallbackCount: 1,
                encodeInFlightCount: 0,
                pendingFrameCount: 0,
                captureToEncodeStartNanoseconds: histogram,
                encodeNanoseconds: histogram
            ),
            subscriber: .init(
                droppedFrameCount: 4,
                resynchronizationCount: 2,
                bufferedChunkCount: 1,
                bufferedByteCount: 200,
                awaitingKeyframeCount: 0,
                queueNanoseconds: histogram,
                firstSynchronizationPointNanoseconds: histogram
            )
        )
        let fixture = try Self.makeFixture(
            subscription: TestDaemonScreenStreamSubscription(events: [.statistics(statistics)])
        )
        let wire = try DaemonScreenStreamWireSession(
            application: fixture.application,
            connectionID: "nested-statistics",
            selectedProtocolVersion: .current,
            transportStatistics: {
                .init(
                    writtenMediaCount: 7,
                    writtenMediaByteCount: 8_000,
                    bufferedElementCount: 1,
                    bufferedByteCount: 250,
                    writeInFlightCount: 1,
                    pendingSendCount: 0,
                    activeStreamTaskCount: 4,
                    queueNanoseconds: .init(
                        sampleCount: 1,
                        totalNanoseconds: 9,
                        maximumNanoseconds: 9,
                        cumulativeBucketCounts: Array(repeating: 1, count: 15)
                    ),
                    writeNanoseconds: .init(
                        sampleCount: 1,
                        totalNanoseconds: 10,
                        maximumNanoseconds: 10,
                        cumulativeBucketCounts: Array(repeating: 1, count: 15)
                    )
                )
            }
        )
        _ = try #require(try await wire.receiveText(
            Self.openText(deviceID: fixture.device.deviceID.rawValue)
        ))
        await wire.markOpenedEventEnqueued()

        let outbound = try #require(try await wire.nextMedia())
        guard case let .text(text, false) = outbound else {
            Issue.record("Expected the nested statistics event as text")
            return
        }
        let event = try JSONDecoder().decode(
            Components.Schemas.ScreenStreamStatisticsEvent.self,
            from: Data(text.utf8)
        )
        #expect(event.statistics.sampledAtMonotonicNanoseconds == 321)
        #expect(event.statistics.epoch == 3)
        #expect(event.statistics.producer.capturedFrameCount == 11)
        #expect(event.statistics.subscriber.droppedFrameCount == 4)
        #expect(event.statistics.transport.writtenMediaCount == 7)
        #expect(event.statistics.transport.bufferedElementCount == 1)
        #expect(event.statistics.transport.activeStreamTaskCount == 4)
        #expect(event.statistics.transport.wirePayloadMaterializationCount == 0)
        #expect(event.statistics.transport.queueNanoseconds.cumulativeBucketCounts.count == 15)

        _ = await wire.disconnect()
        _ = await (await fixture.application.beginShutdown()).value
    }

    @Test("mailbox abort drops buffered media and releases a draining producer without a writer")
    func mailboxAbortDoesNotDeadlock() async {
        let mailbox = DaemonScreenStreamOutboundMailbox<Int>(
            capacity: 1,
            maximumBufferedBytes: 1,
            byteCount: { _ in 1 }
        )
        #expect(await mailbox.send(1))
        let draining = Task {
            await mailbox.finishAndWait()
            return true
        }

        await mailbox.abort()
        #expect(await draining.value)
        #expect(await mailbox.next() == nil)
        #expect(!(await mailbox.send(2)))
    }

    @Test("outbound sequencer repairs producer inversion and aborts sequence gaps")
    func outboundSequencerOrdersAndAbortsGaps() async throws {
        let mailbox = DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>(
            capacity: 4,
            maximumBufferedBytes: 4_096,
            byteCount: { message in
                switch message {
                case let .text(text, _): text.utf8.count
                case let .binary(segments): segments.byteCount
                case let .binarySynchronizationPoint(configuration, keyframe):
                    configuration.byteCount + keyframe.byteCount
                }
            }
        )
        let (pendingSequences, pendingContinuation) = AsyncStream<UInt64>.makeStream(
            bufferingPolicy: .unbounded
        )
        let sequencer = DaemonScreenStreamOutboundSequencer(
            mailbox: mailbox,
            onPendingTextSequence: { sequence in
                _ = pendingContinuation.yield(sequence)
            }
        )
        var pendingIterator = pendingSequences.makeAsyncIterator()
        let secondMessage = try Self.sequencedText(sequence: 2, type: "stream.statistics")
        let second = Task { await sequencer.send(secondMessage) }
        #expect(await pendingIterator.next() == 2)
        #expect(await sequencer.pendingTextSequences() == [2])

        let firstMessage = try Self.sequencedText(sequence: 1, type: "stream.opened")
        #expect(await sequencer.send(firstMessage))
        #expect(await second.value)
        let firstOutbound = try #require(await mailbox.next())
        #expect(try Self.textEvent(firstOutbound).sequence == 1)
        await mailbox.didWrite()
        let secondOutbound = try #require(await mailbox.next())
        #expect(try Self.textEvent(secondOutbound).sequence == 2)
        await mailbox.didWrite()

        let gap = Task {
            await sequencer.send(try! Self.sequencedText(sequence: 4, type: "stream.closed"))
        }
        #expect(await pendingIterator.next() == 4)
        #expect(await sequencer.pendingTextSequences() == [4])
        await sequencer.abort()
        #expect(!(await gap.value))
        #expect(await sequencer.pendingTextSequences().isEmpty)
        #expect(await mailbox.next() == nil)
    }

    private struct Fixture: Sendable {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let application: DaemonApplication
        let clock: FakeRuntimeClock
    }

    private static func makeFixture(
        subscription: any PlatformScreenStreamSubscription,
        inputFixture: FakeInputFixture? = nil,
        foldFixture: FakeFoldFixture? = nil,
        visualSubscription: (any PlatformVisualObservationSubscription)? = nil,
        namespace: DeviceNamespace = .iOSSimulator,
        platform: DevicePlatform = .iOS,
        environment: DeviceEnvironment = .simulator
    ) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: namespace, nativeIdentifier: "daemon-stream"),
            platform: platform,
            environment: environment,
            name: "Stream iPhone",
            runtime: "iOS Test",
            observedState: .started,
            bootIdentity: "daemon-stream-boot",
            observedMonotonicNanoseconds: 1
        )
        let geometry = try Self.geometry()
        let screenshot = try PlatformScreenshot(
            png: Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82,
                       0, 0, 0, 200, 0, 0, 1, 144]),
            geometry: geometry,
            sha256: String(repeating: "a", count: 64)
        )
        let adapter = FakeSessionAdapter(
            namespace: namespace,
            devices: [device],
            outputFixture: FakeOutputFixture(
                screen: geometry,
                screenshot: screenshot,
                perceptionByApplicationID: [:],
                screenStreamSubscription: subscription,
                visualObservationSubscription: visualSubscription
            ),
            inputFixture: inputFixture,
            foldFixture: foldFixture
        )
        let clock = FakeRuntimeClock(now: 100)
        let runtimeService = try DaemonRuntimeService(
            daemonBootID: "daemon-stream-wire",
            adapters: [adapter],
            clock: clock,
            idGenerator: FakeIDGenerator()
        )
        return Fixture(
            device: device,
            adapter: adapter,
            application: DaemonApplication(
                runtimeService: runtimeService,
                screenStreamClock: clock
            ),
            clock: clock
        )
    }

    private static func geometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2,
            devicePhysicalOrientation: .portrait
        )
    }

    private static func visualSample(
        fill: UInt8,
        sequence: UInt64
    ) throws -> PlatformVisualSample {
        try PlatformVisualSample(
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: 100 + sequence,
            geometry: geometry(),
            luma: Data(repeating: fill, count: VisualObservationLimits.sampleByteCount)
        )
    }

    private static func chunk(
        kind: ScreenStreamChunkKind = .keyframe,
        sequence: UInt64,
        payload: Data
    ) throws -> EncodedScreenChunk {
        try EncodedScreenChunk(
            kind: kind,
            codec: .h264,
            format: .avcc,
            epoch: ScreenStreamEpoch(rawValue: 1),
            sequence: sequence,
            capturedAtMonotonicNanoseconds: 100,
            geometry: geometry(),
            payload: payload
        )
    }

    private static func openText(deviceID: String, watch: Bool = false) throws -> String {
        try text(Components.Schemas.ScreenStreamOpen(
            _type: .stream_open,
            requestId: "request-open",
            deviceId: deviceID,
            clientKind: .test,
            clientInstanceId: watch ? "daemon-stream-watcher" : "daemon-stream-tests",
            watch: watch ? true : nil
        ))
    }

    private static func controlText(type: String, requestID: String) throws -> String {
        switch type {
        case "stream.requestKeyframe":
            return try text(Components.Schemas.ScreenStreamRequestKeyframe(
                _type: .stream_requestKeyframe,
                requestId: requestID
            ))
        case "ping":
            return try text(Components.Schemas.ScreenStreamPing(
                _type: .ping,
                requestId: requestID,
                clientSentAtMonotonicNanoseconds: 42
            ))
        case "stream.close":
            return try text(Components.Schemas.ScreenStreamClose(
                _type: .stream_close,
                requestId: requestID
            ))
        default:
            return #"{"type":"\#(type)","requestId":"\#(requestID)"}"#
        }
    }

    private static func pointerText(
        requestID: String,
        gestureID: String,
        sequence: UInt64,
        phase: Components.Schemas.ScreenStreamPointerPhase,
        x: Double,
        y: Double
    ) throws -> String {
        try text(Components.Schemas.ScreenStreamPointer(
            _type: .stream_pointer,
            requestId: requestID,
            gestureId: gestureID,
            gestureSequence: sequence,
            contacts: [.init(id: 0, phase: phase, point: .init(x: x, y: y))]
        ))
    }

    /// A frame with one entry per finger: `(id, phase, x)`, every finger at y 0.5.
    private static func pointerFrameText(
        requestID: String,
        gestureID: String,
        sequence: UInt64,
        fingers: [(id: Int32, phase: Components.Schemas.ScreenStreamPointerPhase, x: Double)]
    ) throws -> String {
        try text(Components.Schemas.ScreenStreamPointer(
            _type: .stream_pointer,
            requestId: requestID,
            gestureId: gestureID,
            gestureSequence: sequence,
            contacts: fingers.map { .init(id: $0.id, phase: $0.phase, point: .init(x: $0.x, y: 0.5)) }
        ))
    }

    private static func commandText(
        requestID: String,
        command: Components.Schemas.ScreenStreamCommandKind,
        textValue: String?,
        degrees: Double? = nil,
        orientation: Components.Schemas.DevicePhysicalOrientation? = nil
    ) throws -> String {
        try text(Components.Schemas.ScreenStreamCommand(
            _type: .stream_command,
            requestId: requestID,
            command: command,
            text: textValue,
            degrees: degrees,
            orientation: orientation
        ))
    }

    private static func sequencedText(
        sequence: UInt64,
        type: String
    ) throws -> DaemonScreenStreamOutbound {
        .text(
            #"{"version":{"major":0,"minor":1},"sequence":\#(sequence),"type":"\#(type)","correlationId":"sequencer-\#(sequence)"}"#,
            terminal: type == "stream.closed"
        )
    }

    private static func text<Model: Encodable>(_ model: Model) throws -> String {
        let data = try JSONEncoder().encode(model)
        return try #require(String(data: data, encoding: .utf8))
    }

    private static func textEvent(
        _ outbound: DaemonScreenStreamOutbound
    ) throws -> TextEvent {
        guard case let .text(text, _) = outbound else {
            Issue.record("Expected a textual screen stream event")
            throw TrailError(code: .internal, message: "Expected textual event.")
        }
        return try JSONDecoder().decode(
            TextEvent.self,
            from: Data(text.utf8)
        )
    }

    private static func consumeTerminal(
        from wire: DaemonScreenStreamWireSession
    ) async throws -> TextEvent {
        do {
            _ = try await wire.nextMedia()
            Issue.record("Expected a typed screen stream terminal")
            throw TrailError(code: .internal, message: "Expected a stream terminal.")
        } catch let terminal as ScreenStreamTerminal {
            return try textEvent(try #require(try await wire.mediaFailed(terminal)))
        }
    }
}

private final class TestDaemonScreenStreamSubscription: PlatformScreenStreamSubscription, Sendable {
    private struct State {
        var events: [ScreenStreamEvent]
        var waiters: [CheckedContinuation<ScreenStreamEvent?, Never>] = []
        var cancelled = false
        var cancelCount = 0
        var keyframeRequestCount = 0
        var terminal: ScreenStreamTerminal?
    }

    private let state: Mutex<State>
    let codec: ScreenStreamCodec

    init(
        events: [ScreenStreamEvent] = [],
        terminal: ScreenStreamTerminal? = nil,
        codec: ScreenStreamCodec = .h264
    ) {
        state = Mutex(State(events: events, terminal: terminal))
        self.codec = codec
    }

    var cancelCount: Int { state.withLock { $0.cancelCount } }
    var keyframeRequestCount: Int { state.withLock { $0.keyframeRequestCount } }

    func next() async throws(ScreenStreamTerminal) -> ScreenStreamEvent? {
        if let terminal = state.withLock({ state -> ScreenStreamTerminal? in
            defer { state.terminal = nil }
            return state.terminal
        }) {
            throw terminal
        }
        return await withCheckedContinuation { continuation in
            let immediate = state.withLock { state -> ScreenStreamEvent?? in
                if state.cancelled { return .some(nil) }
                if !state.events.isEmpty { return .some(state.events.removeFirst()) }
                state.waiters.append(continuation)
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }
    }

    func requestKeyframe() {
        state.withLock { $0.keyframeRequestCount += 1 }
    }

    func cancel() {
        let waiters = state.withLock { state -> [CheckedContinuation<ScreenStreamEvent?, Never>] in
            guard !state.cancelled else { return [] }
            state.cancelled = true
            state.cancelCount += 1
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters {
            waiter.resume(returning: nil)
        }
    }
}

private final class TestDaemonVisualObservationSubscription:
    PlatformVisualObservationSubscription,
    Sendable
{
    private struct State: Sendable {
        let samples: [PlatformVisualSample]
        var index = 0
        var cancelled = false
        var cancelCount = 0
    }

    private let state: Mutex<State>

    init(_ samples: [PlatformVisualSample]) {
        state = Mutex(State(samples: samples))
    }

    var cancelCount: Int { state.withLock { $0.cancelCount } }

    func latest() async throws -> PlatformVisualSample {
        try state.withLock { state in
            guard !state.cancelled else { throw CancellationError() }
            guard !state.samples.isEmpty else {
                throw TrailError(
                    code: .internal,
                    message: "The test visual sample script is empty."
                )
            }
            let sample = state.samples[min(state.index, state.samples.count - 1)]
            state.index += 1
            return sample
        }
    }

    func cancel() {
        state.withLock { state in
            guard !state.cancelled else { return }
            state.cancelled = true
            state.cancelCount += 1
        }
    }

}

@Suite("Daemon screen stream touch path")
struct DaemonScreenStreamTouchPathTests {
    @Test("a touch path on the wire keeps at most start, middle and end (a multi-finger pinch's long path)")
    func wirePathKeepsThree() {
        #expect(DaemonScreenStreamWireSession.wirePath([1]) == [1])
        #expect(DaemonScreenStreamWireSession.wirePath([1, 2, 3]) == [1, 2, 3])
        #expect(DaemonScreenStreamWireSession.wirePath(Array(0 ..< 21)) == [0, 10, 20])
    }
}
