import Foundation
import Synchronization
import Testing
@testable import TrailIOSDevice
import TrailRuntime
import TrailRuntimeTestSupport

@Suite("Physical iPhone screen stream hub (I1-d)", .timeLimit(.minutes(1)))
struct IOSDeviceScreenStreamTests {
    private static let udid = "00008130-001A2B3C4D5E6F78"
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)
    private static let screen = IOSDevicePixelSize(width: 1206, height: 2622)

    /// The configuration stub: the VPS bytes stand for the hvcC, so changing them changes the configuration.
    private static let configure: IOSDeviceScreenStreamHub.Configure = { vps, _, _, visible in
        IOSDeviceHEVCConfiguration(hvcC: vps, visiblePixels: visible ?? IOSDeviceScreenStreamTests.screen)
    }

    private struct Rig {
        let generation: FakeGeneration
        let marker: IOSDeviceMediaMarker
        let hub: IOSDeviceScreenStreamHub
        let clock: FakeRuntimeClock
    }

    // swiftlint:disable:next force_try
    static let screenGeometry = try! ScreenGeometry(
        viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
        pixelSize: ScreenPixelSize(width: 1206, height: 2622),
        scale: 3
    )

    private static func rig(
        marker: IOSDeviceMediaMarker? = nil,
        idleLinger: Duration = .zero,
        takeoverGrace: Duration = .milliseconds(750)
    ) -> Rig {
        let generation = FakeGeneration(transport: .usb, lock: .unlocked, events: { _ in })
        let marker = marker ?? IOSDeviceMediaMarker(directory: nil, udid: udid)
        let clock = FakeRuntimeClock()
        let hub = IOSDeviceScreenStreamHub(
            generation: generation,
            deviceID: deviceID,
            marker: marker,
            clock: clock,
            idleLinger: idleLinger,
            takeoverGrace: takeoverGrace,
            screenGeometry: { IOSDeviceScreenStreamTests.screenGeometry },
            configure: configure
        )
        return Rig(generation: generation, marker: marker, hub: hub, clock: clock)
    }

    private static func parameterSets(_ vps: UInt8, size: IOSDevicePixelSize = IOSDeviceScreenStreamTests.screen) -> IOSDeviceStreamEvent {
        .parameterSets(vps: Data([vps]), sps: Data([2]), pps: Data([3]), visiblePixels: size)
    }

    private static func accessUnit(_ byte: UInt8, sync: Bool) -> IOSDeviceStreamEvent {
        .accessUnit(Data([0, 0, 0, 1, byte]), isSync: sync, rtpTimestamp: UInt32(byte))
    }

    /// `next()` with its typed error erased, so tests can `catch` it by cast.
    private static func nextEvent(_ subscription: any PlatformScreenStreamSubscription) async throws -> ScreenStreamEvent? {
        try await subscription.next()
    }

    private static func nextChunk(_ subscription: any PlatformScreenStreamSubscription) async throws -> EncodedScreenChunk {
        while let event = try await subscription.next() {
            if case let .chunk(chunk) = event { return chunk }
        }
        throw TrailError(code: .cancelled, message: "the stream ended")
    }

    private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 500 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func reason(of error: TrailError) -> String? {
        error.details.first { $0.key == "reason" }?.value
    }

    // MARK: Lifecycle

    @Test("The device stream opens with the first subscriber and closes, confirmed, with the last one")
    func opensLazilyAndClosesWithTheLastSubscriber() async throws {
        let rig = Self.rig()
        #expect(rig.generation.openedSessions.isEmpty)

        let first = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 1)
        let stream = try #require(rig.generation.stream)
        #expect(stream.keyframeRequests == 1)
        // Marked from before the stream is asked for until its stop is confirmed.
        #expect(rig.marker.ids() == [rig.generation.openedSessions[0].uuidString.lowercased()])

        let second = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 1, "one device stream serves every subscriber")

        first.cancel()
        try await Task.sleep(for: .milliseconds(50))
        #expect(stream.closeCount == 0, "a subscriber is still watching")

        second.cancel()
        await Self.waitUntil { stream.closeCount == 1 }
        #expect(stream.closeCount == 1)
        await Self.waitUntil { rig.marker.ids().isEmpty }
        #expect(rig.marker.ids().isEmpty)
        #expect(rig.generation.listedMedia.streams.isEmpty)

        // Visible again: a new stream, a new session id.
        let third = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 2)
        #expect(rig.generation.openedSessions[0] != rig.generation.openedSessions[1])
        third.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("Shutdown ends the subscribers and stops the device stream before it reports absence")
    func shutdownStopsTheStream() async throws {
        let rig = Self.rig()
        let subscription = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)

        let report = await rig.hub.shutdown()
        #expect(report.resourceAbsenceProven)
        #expect(stream.closeCount == 1)
        #expect(rig.marker.ids().isEmpty)
        #expect(try await subscription.next() == nil)
        await #expect(throws: TrailError.self) { try await rig.hub.openScreenStream() }
    }

    @Test("A stop the device did not confirm is reported and stays marked for the next open")
    func unconfirmedStopStaysMarked() async throws {
        let rig = Self.rig()
        _ = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        stream.failClose(with: .timeout("no answer"))

        let report = await rig.hub.shutdown()
        #expect(!report.resourceAbsenceProven)
        #expect(report.failures.count == 1)
        #expect(rig.marker.ids() == [stream.sessionID.uuidString.lowercased()])
    }

    // MARK: Chunks

    @Test("A configuration chunk (hvcC) comes before the keyframe and the deltas, with the visible geometry")
    func configurationBeforeKeyframe() async throws {
        let rig = Self.rig()
        let subscription = try await rig.hub.openScreenStream()
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(1, sync: true))
        rig.generation.emit(Self.accessUnit(2, sync: false))

        let configuration = try await Self.nextChunk(subscription)
        let keyframe = try await Self.nextChunk(subscription)
        let delta = try await Self.nextChunk(subscription)
        #expect(configuration.kind == .configuration)
        #expect(configuration.codec == .hevc)
        #expect(configuration.format == .avcc)
        #expect(configuration.payload == Data([7]))
        #expect(try configuration.geometry.pixelSize == ScreenPixelSize(width: 1206, height: 2622))
        #expect(configuration.geometry == Self.screenGeometry)
        #expect(configuration.geometry.orientation == .portrait)
        #expect(keyframe.kind == .keyframe)
        #expect(keyframe.payload == Data([0, 0, 0, 1, 1]))
        #expect(delta.kind == .delta)
        #expect(configuration.epoch == keyframe.epoch && keyframe.epoch == delta.epoch)
        #expect(configuration.sequence < keyframe.sequence && keyframe.sequence < delta.sequence)
        _ = await rig.hub.shutdown()
    }

    @Test("Frames before the first parameter sets are dropped, not decoded blind")
    func framesBeforeConfigurationAreDropped() async throws {
        let rig = Self.rig()
        let subscription = try await rig.hub.openScreenStream()
        rig.generation.emit(Self.accessUnit(1, sync: true))
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(2, sync: true))

        let configuration = try await Self.nextChunk(subscription)
        let keyframe = try await Self.nextChunk(subscription)
        #expect(configuration.kind == .configuration)
        #expect(keyframe.payload == Data([0, 0, 0, 1, 2]))
        _ = await rig.hub.shutdown()
    }

    @Test("A late subscriber gets the configuration with the next keyframe, never a delta before it")
    func lateSubscriber() async throws {
        let rig = Self.rig()
        let first = try await rig.hub.openScreenStream()
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(1, sync: true))
        _ = try await Self.nextChunk(first)
        _ = try await Self.nextChunk(first)
        let stream = try #require(rig.generation.stream)
        let requestsBefore = stream.keyframeRequests

        let late = try await rig.hub.openScreenStream()
        #expect(stream.keyframeRequests == requestsBefore + 1, "a keyframe is requested for the new subscriber")
        rig.generation.emit(Self.accessUnit(2, sync: false))
        rig.generation.emit(Self.accessUnit(3, sync: true))

        let configuration = try await Self.nextChunk(late)
        let keyframe = try await Self.nextChunk(late)
        #expect(configuration.kind == .configuration)
        #expect(configuration.payload == Data([7]))
        #expect(keyframe.kind == .keyframe)
        #expect(keyframe.payload == Data([0, 0, 0, 1, 3]))
        _ = await rig.hub.shutdown()
    }

    @Test("A parameter-set change gives a new configuration; a new picture size gives a new epoch")
    func parameterSetChange() async throws {
        let rig = Self.rig()
        let subscription = try await rig.hub.openScreenStream()
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(1, sync: true))
        let first = try await Self.nextChunk(subscription)
        _ = try await Self.nextChunk(subscription)

        // Same picture, other parameter sets: new configuration, same epoch.
        rig.generation.emit(Self.parameterSets(8))
        rig.generation.emit(Self.accessUnit(2, sync: true))
        let second = try await Self.nextChunk(subscription)
        _ = try await Self.nextChunk(subscription)
        #expect(second.kind == .configuration)
        #expect(second.payload == Data([8]))
        #expect(second.epoch == first.epoch)

        // The picture changed (the phone rotated): new geometry, new epoch.
        rig.generation.emit(Self.parameterSets(9, size: IOSDevicePixelSize(width: 2622, height: 1206)))
        rig.generation.emit(Self.accessUnit(3, sync: true))
        let third = try await Self.nextChunk(subscription)
        _ = try await Self.nextChunk(subscription)
        #expect(third.payload == Data([9]))
        #expect(third.epoch > second.epoch)
        // The geometry is the screen's, not the encoded picture's.
        #expect(third.geometry == Self.screenGeometry)
        _ = await rig.hub.shutdown()
    }

    @Test("The configuration and keyframe the open already delivered are kept, not thrown away by a request")
    func firstSubscriberKeepsTheOpensSynchronizationPoint() async throws {
        let rig = Self.rig()
        rig.generation.emitDuringOpen([Self.parameterSets(7), Self.accessUnit(1, sync: true)])
        let subscription = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        #expect(stream.keyframeRequests == 0, "nothing to ask for: the keyframe is already queued")

        let configuration = try await Self.nextChunk(subscription)
        let keyframe = try await Self.nextChunk(subscription)
        #expect(configuration.kind == .configuration)
        #expect(keyframe.kind == .keyframe)
        _ = await rig.hub.shutdown()
    }

    @Test("A keyframe request nobody answered is sent again after its deadline, not blocked forever")
    func keyframeRequestIsRetried() async throws {
        let rig = Self.rig()
        _ = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        #expect(stream.keyframeRequests == 1)

        // Parameter sets changed and only deltas flow: a keyframe is wanted, one is already on its way.
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(1, sync: false))
        #expect(stream.keyframeRequests == 1, "inside the deadline the request is not repeated")

        rig.clock.advance(to: IOSDeviceScreenStreamHub.keyframeRetryNanoseconds + 1)
        rig.generation.emit(Self.accessUnit(2, sync: false))
        #expect(stream.keyframeRequests == 2, "the lost request is sent again")

        // A keyframe clears the wait: the next request goes out at once.
        rig.generation.emit(Self.accessUnit(3, sync: true))
        rig.generation.emit(Self.parameterSets(8))
        rig.generation.emit(Self.accessUnit(4, sync: false))
        #expect(stream.keyframeRequests == 3)
        _ = await rig.hub.shutdown()
    }

    @Test("While a subscriber waits for its keyframe, deltas re-ask the device after the deadline")
    func waitingSubscriberKeepsAsking() async throws {
        let rig = Self.rig()
        // The device ignores the open's first request (its encoder is starting) and sends only deltas.
        rig.generation.emitDuringOpen([Self.parameterSets(7)])
        _ = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)

        rig.generation.emit(Self.accessUnit(1, sync: false))
        let first = stream.keyframeRequests
        #expect(first >= 1, "a waiting subscriber gets a request on the way")
        rig.generation.emit(Self.accessUnit(2, sync: false))
        #expect(stream.keyframeRequests == first, "inside the deadline the request is not repeated")
        rig.clock.advance(to: IOSDeviceScreenStreamHub.keyframeRetryNanoseconds + 1)
        rig.generation.emit(Self.accessUnit(3, sync: false))
        #expect(stream.keyframeRequests == first + 1, "the subscriber still waits: the hub asks again")
        _ = await rig.hub.shutdown()
    }

    @Test("A viewer that re-subscribes within the linger keeps the same device stream; it stops after the linger")
    func lingerKeepsTheStreamAcrossAQuickResubscribe() async throws {
        let rig = Self.rig(idleLinger: .milliseconds(200))
        let first = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        first.cancel()
        let second = try await rig.hub.openScreenStream()
        #expect(rig.generation.stream === stream, "no stop and start on the iPhone")
        #expect(stream.closeCount == 0)

        second.cancel()
        await Self.waitUntil { stream.closeCount == 1 }
        #expect(stream.closeCount == 1, "the media session is freed once nobody watches")
        _ = await rig.hub.shutdown()
    }

    @Test("A stalled stream asks for a keyframe again")
    func stalledRequestsKeyframe() async throws {
        let rig = Self.rig()
        _ = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        let before = stream.keyframeRequests
        rig.generation.emit(.stalled("no video datagram for 4 s"))
        #expect(stream.keyframeRequests == before + 1)
        _ = await rig.hub.shutdown()
    }

    @Test("An ended stream is a producer failure: the device disconnected")
    func endedIsProducerFailure() async throws {
        let rig = Self.rig()
        let subscription = try await rig.hub.openScreenStream()
        rig.generation.emit(.ended("tunnel closed"))

        do {
            while try await Self.nextEvent(subscription) != nil {}
            Issue.record("the subscription ended without a failure")
        } catch let terminal as ScreenStreamTerminal {
            #expect(terminal.disposition == .producerFailure)
            #expect(terminal.error.code == .deviceNotReady)
            #expect(Self.reason(of: terminal.error) == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
        }
        await #expect(throws: TrailError.self) { try await rig.hub.openScreenStream() }
        let stream = try #require(rig.generation.stream)
        await Self.waitUntil { stream.closeCount == 1 }
        #expect(stream.closeCount == 1, "the session is stopped on the device even after the stream ended")
        _ = await rig.hub.shutdown()
    }

    // MARK: Stream ownership

    @Test("Another client's stream does not stop the mirror from opening, and is never touched")
    func foreignStreamIsTakenOver() async throws {
        let rig = Self.rig()
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: UUID().uuidString, remoteSSRC: 7)]
        )
        let first = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 1, "the device moves the video to the newest session")
        #expect(rig.generation.stoppedSessions.isEmpty, "theirs is never stopped")
        first.cancel()

        // A stream whose owner the device did not name, or an answer too unfamiliar to tell: same.
        rig.generation.listedMedia = IOSDeviceMediaStatus(running: true, streams: [IOSDeviceMediaStream(clientSessionID: nil)])
        let second = try await rig.hub.openScreenStream()
        second.cancel()
        rig.generation.listedMedia = IOSDeviceMediaStatus(running: true, listed: false, streams: [])
        let third = try await rig.hub.openScreenStream()
        third.cancel()
        #expect(rig.generation.stoppedSessions.isEmpty)
        _ = await rig.hub.shutdown()
    }

    @Test("An orphan of ours is stopped by name, then the mirror opens; the marker is struck")
    func ourOrphanIsCleaned() async throws {
        let rig = Self.rig()
        let orphan = UUID()
        rig.marker.add(orphan)
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: orphan.uuidString, remoteSSRC: 5)]
        )

        let subscription = try await rig.hub.openScreenStream()
        #expect(rig.generation.stoppedSessions == [orphan])
        #expect(rig.generation.openedSessions.count == 1)
        #expect(!rig.marker.ids().contains(orphan.uuidString.lowercased()))
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("Our orphan is stopped by name beside another client's stream, which is left alone")
    func orphanThenForeign() async throws {
        let rig = Self.rig()
        let orphan = UUID()
        rig.marker.add(orphan)
        let foreign = UUID().uuidString
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [
                IOSDeviceMediaStream(clientSessionID: orphan.uuidString, remoteSSRC: 5),
                IOSDeviceMediaStream(clientSessionID: foreign, remoteSSRC: 6),
            ]
        )
        let subscription = try await rig.hub.openScreenStream()
        #expect(rig.generation.stoppedSessions == [orphan], "only the orphan was named")
        #expect(rig.generation.openedSessions.count == 1)
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("An orphan the device will not stop alone is left to its timeout, never a blind stop-all")
    func orphanKeptByForeign() async throws {
        let rig = Self.rig()
        let orphan = UUID()
        rig.marker.add(orphan)
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: orphan.uuidString)]
        )
        rig.generation.failStop(with: .kept("others run"))
        let subscription = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 1)
        #expect(rig.marker.ids().contains(orphan.uuidString.lowercased()), "still ours until a stop is confirmed")
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    // MARK: Another client takes the screen

    private static let grace: UInt64 = 750_000_000

    /// A mirror showing its first keyframe, so frames are counted from here.
    private static func streaming(_ rig: Rig) async throws -> any PlatformScreenStreamSubscription {
        let subscription = try await rig.hub.openScreenStream()
        rig.generation.emit(Self.parameterSets(7))
        rig.generation.emit(Self.accessUnit(1, sync: true))
        _ = try await Self.nextChunk(subscription)
        return subscription
    }

    /// Stalls, then lets the grace pass on the fake clock and waits for the check's decision.
    private static func stallAndDecide(_ rig: Rig, framesDuringGrace: [IOSDeviceStreamEvent] = []) async {
        rig.generation.emit(.stalled("no video datagram for 1.5 s"))
        await rig.clock.waitForPendingSleeps(1)
        for event in framesDuringGrace { rig.generation.emit(event) }
        rig.clock.advance(by: grace)
        await rig.hub.takeoverCheckFinished()
    }

    @Test("A stall with no frame and another client's stream pauses the mirror with media_session_taken")
    func anotherClientTakesTheScreen() async throws {
        let rig = Self.rig(takeoverGrace: .nanoseconds(Int64(Self.grace)))
        let subscription = try await Self.streaming(rig)
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: UUID().uuidString, remoteSSRC: 9)]
        )

        await Self.stallAndDecide(rig)

        var terminal: ScreenStreamTerminal?
        do {
            while try await subscription.next() != nil {}
        } catch {
            terminal = error
        }
        let ended = try #require(terminal)
        // A subscriber failure, not the producer's: the Session and its input stay. Not retryable: reopening
        // on its own would fight the other client.
        #expect(ended == .subscriberFailure(IOSDeviceMirrorError.taken(Self.deviceID)))
        #expect(rig.generation.stream?.closeCount == 1, "ours is stopped, freeing the microphone")
        _ = await rig.hub.shutdown()
    }

    @Test("Opening again after the screen was taken starts a new session")
    func openingAgainTakesTheScreenBack() async throws {
        let rig = Self.rig(takeoverGrace: .nanoseconds(Int64(Self.grace)))
        _ = try await Self.streaming(rig)
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: UUID().uuidString, remoteSSRC: 9)]
        )
        await Self.stallAndDecide(rig)

        let again = try await rig.hub.openScreenStream()

        #expect(rig.generation.openedSessions.count == 2)
        again.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("A stall the device answers with a frame keeps the mirror, even with another stream listed")
    func stallAnsweredKeepsTheMirror() async throws {
        let rig = Self.rig(takeoverGrace: .nanoseconds(Int64(Self.grace)))
        let subscription = try await Self.streaming(rig)
        rig.generation.listedMedia = IOSDeviceMediaStatus(
            running: true,
            streams: [IOSDeviceMediaStream(clientSessionID: UUID().uuidString)]
        )

        await Self.stallAndDecide(rig, framesDuringGrace: [Self.accessUnit(2, sync: true)])

        #expect(rig.generation.stream?.closeCount == 0)
        rig.generation.emit(Self.accessUnit(3, sync: false))
        _ = try await Self.nextChunk(subscription)
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("A silent stall with no other client keeps waiting (a slow link)")
    func silentStallWithoutAnotherClientKeepsTheMirror() async throws {
        let rig = Self.rig(takeoverGrace: .nanoseconds(Int64(Self.grace)))
        let subscription = try await Self.streaming(rig)

        await Self.stallAndDecide(rig)

        #expect(rig.generation.stream?.closeCount == 0)
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("Whose stream the media server runs", arguments: [
        // (listed client sessions, expected "another client")
        ([String?](), false),
        (["ours"], false),
        (["ours", "theirs"], true),
        ([nil], true), // an unnamed stream is never ours
    ] as [([String?], Bool)])
    func anotherClientStreams(listed: [String?], expected: Bool) {
        let status = IOSDeviceMediaStatus(running: !listed.isEmpty, streams: listed.map { IOSDeviceMediaStream(clientSessionID: $0) })
        #expect(IOSDeviceScreenStreamHub.anotherClientStreams(status, ours: ["ours"]) == expected)
    }

    @Test("A marked session the device no longer lists is struck without a stop")
    func vanishedMarkIsStruck() async throws {
        let rig = Self.rig()
        let gone = UUID()
        rig.marker.add(gone)
        let subscription = try await rig.hub.openScreenStream()
        #expect(rig.generation.stoppedSessions.isEmpty)
        #expect(!rig.marker.ids().contains(gone.uuidString.lowercased()))
        subscription.cancel()
        _ = await rig.hub.shutdown()
    }

    @Test("Open failures map to stable reasons; only a refusal strikes the marker")
    func openFailures() async throws {
        let cases: [(IOSDeviceMediaFailure, String, Bool)] = [
            (.refused("no"), "media_stream_refused", false),
            (.tunnelLost("gone"), PhysicalDeviceDiagnostic.deviceDisconnected.rawValue, true),
            (.unavailable("link"), "service_link_lost", true),
            (.timeout("slow"), "media_stream_open_failed", true),
        ]
        for (failure, reason, stillMarked) in cases {
            let rig = Self.rig()
            rig.generation.failOpen(with: failure)
            do {
                _ = try await rig.hub.openScreenStream()
                Issue.record("the stream opened")
            } catch let error as TrailError {
                // Only a lost connection retires the Session.
                let disconnected = reason == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue
                #expect(error.code == (disconnected ? .deviceNotReady : .capabilityUnavailable))
                #expect(Self.reason(of: error) == reason)
                #expect(error.isGenerationIntact == !disconnected)
            }
            // A start cut off may have reached the device: its session stays marked for cleanup.
            #expect(rig.marker.ids().isEmpty != stillMarked)
        }
    }

    @Test("A screen size the device does not give stops the open before it touches the media server")
    func missingScreenSize() async throws {
        let generation = FakeGeneration(transport: .usb, lock: .unlocked, events: { _ in })
        generation.setDisplay(IOSDeviceDisplayInfo(widthPixels: 1206, heightPixels: nil, scale: 3))
        let hub = IOSDeviceScreenStreamHub(
            generation: generation,
            deviceID: Self.deviceID,
            marker: IOSDeviceMediaMarker(directory: nil, udid: Self.udid),
            clock: FakeRuntimeClock(),
            idleLinger: .zero,
            screenGeometry: { try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: Self.deviceID) },
            configure: Self.configure
        )
        do {
            _ = try await hub.openScreenStream()
            Issue.record("the stream opened without a screen size")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(Self.reason(of: error) == "screen_size_unavailable")
        }
        #expect(generation.openedSessions.isEmpty)
    }

    @Test("The status read failing is a retryable not-ready, not a guess")
    func statusFailure() async throws {
        let rig = Self.rig()
        rig.generation.failMediaStatus(with: .tunnelLost("tunnel"))
        do {
            _ = try await rig.hub.openScreenStream()
            Issue.record("the stream opened")
        } catch let error as TrailError {
            #expect(Self.reason(of: error) == PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)
            #expect(!error.isGenerationIntact)
        }
        #expect(rig.generation.openedSessions.isEmpty)
        // A dropped link with the tunnel alive leaves the Session.
        let alive = Self.rig()
        alive.generation.failMediaStatus(with: .unavailable("link"))
        do {
            _ = try await alive.hub.openScreenStream()
            Issue.record("the stream opened")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(Self.reason(of: error) == "service_link_lost")
            #expect(error.isGenerationIntact)
        }
    }

    @Test("Re-subscribing during the idle linger cancels the earlier linger so sequential streams stay open")
    func resubscribeCancelsStaleLinger() async throws {
        let rig = Self.rig(idleLinger: .milliseconds(120))
        let first = try await rig.hub.openScreenStream()
        let stream = try #require(rig.generation.stream)
        first.cancel()

        // Halfway through the first linger, a second subscriber opens and closes just before the first
        // linger's original deadline. If the first linger was not cancelled, it fires during the brief
        // gap after `second.cancel()` and closes the device stream prematurely.
        try await Task.sleep(for: .milliseconds(60))
        let second = try await rig.hub.openScreenStream()
        #expect(rig.generation.openedSessions.count == 1)
        try await Task.sleep(for: .milliseconds(45))
        second.cancel()

        // Past the first linger's 120 ms deadline (105 ms + 40 ms = 145 ms), well before the second's (225 ms).
        try await Task.sleep(for: .milliseconds(40))
        #expect(stream.closeCount == 0, "stale linger from the first close must not stop the stream early")

        // After the second linger completes, the stream closes once.
        await Self.waitUntil { stream.closeCount == 1 }
        #expect(stream.closeCount == 1)
        _ = await rig.hub.shutdown()
    }
}
