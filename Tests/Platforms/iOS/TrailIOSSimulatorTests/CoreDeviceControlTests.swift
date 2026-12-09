import Foundation
import Synchronization
import Testing
import TrailRuntime
@preconcurrency import XPC
@testable import TrailIOSSimulator

@Suite("CoreDevice lit-panel settle policy")
struct CoreDeviceSettleTests {
    @Test("A closed fold at rest implies the cover; a matching stable report earns the override")
    func restingClosed() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        #expect(machine.state(at: 0) == .settled(.cover, basis: .hinge))

        machine.observe(report: report(active: .cover), at: 0.1)
        #expect(machine.state(at: 0.1) == .settled(.cover, basis: .reported))
    }

    @Test("While the hinge moves the panel is transitioning")
    func foldMoving() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(angleDegrees: 40, at: 1)
        #expect(machine.state(at: 1.2) == .transitioning(.foldMoving))
        machine.observe(angleDegrees: 130, at: 1.5)
        #expect(machine.state(at: 2.0) == .transitioning(.foldMoving))
        #expect(machine.state(at: 2.1) == .settled(.inner, basis: .hinge))
    }

    @Test("Jitter within the epsilon is not motion")
    func jitterIsNotMotion() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 130, at: 0)
        machine.observe(angleDegrees: 130.3, at: 1)
        machine.observe(angleDegrees: 129.8, at: 1.1)
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .hinge))
    }

    /// An open-fold trace: the hinge reaches 130° in 0.5 s, then `active` flips
    /// inner→cover→inner→cover→inner over ~2 s before it holds.
    @Test("Display.active oscillating after a fold shows the fold angle until it holds")
    func oscillationAfterFold() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 60, at: 0.25)
        machine.observe(angleDegrees: 130, at: 0.5)
        for (time, panel) in [(0.6, IOSFoldPanel.inner), (1.0, .cover), (1.5, .inner), (2.0, .cover), (2.5, .inner)] {
            machine.observe(report: report(active: panel), at: time)
            #expect(machine.state(at: time + 0.1) != .settled(.cover, basis: .reported))
        }
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 2.9) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 3.1) == .settled(.inner, basis: .reported))
    }

    @Test("A report that never settles leaves the fold angle in charge")
    func oscillationTimeout() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(angleDegrees: 130, at: 0.5)
        var time = 0.6
        var panel = IOSFoldPanel.cover
        while time < 6 {
            machine.observe(report: report(active: panel), at: time)
            panel = panel == .cover ? .inner : .cover
            time += 0.3
        }
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 4.0) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 6.0) == .settled(.inner, basis: .hinge))
    }

    @Test("Display.active naming a panel whose backlight is off is ignored for the fold angle")
    func backlightOffNamedPanel() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 130, at: 0)
        machine.observe(report: report(active: .cover, activeBacklight: "off"), at: 0)
        #expect(machine.state(at: 1) == .settled(.inner, basis: .hinge))
    }

    @Test("A reported panel disagreeing with a resting hinge wins once stable")
    func reportOverridesHinge() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 130, at: 0)
        machine.observe(report: report(active: .inner), at: 0)
        machine.observe(report: report(active: .cover), at: 1)
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 1.7) == .settled(.cover, basis: .reported))
    }

    @Test("Mid-fold angles keep the last implied panel; with no evidence it is unknown")
    func hysteresisAndNoEvidence() {
        var machine = IOSLitPanelSettle()
        #expect(machine.state(at: 0) == .transitioning(.noEvidence))
        machine.observe(angleDegrees: 45, at: 0)
        #expect(machine.state(at: 1) == .transitioning(.noEvidence))
        machine.observe(angleDegrees: 130, at: 1)
        machine.observe(angleDegrees: 45, at: 2)
        #expect(machine.state(at: 3) == .settled(.inner, basis: .hinge))
    }

    @Test("A legacy report without activity changes nothing")
    func legacyIgnored() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: IOSCoreDeviceDisplayReport(displays: [
            panel(.cover, active: nil, backlight: "unknown"),
            panel(.inner, active: nil, backlight: "unknown"),
        ]), at: 0)
        #expect(machine.state(at: 1) == .settled(.cover, basis: .hinge))
    }

    @Test("The panel the hinge opened to confirms immediately once it draws, without waiting for Display.active")
    func panelDrawnConfirmsOpeningImmediately() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 60, at: 1.0)
        machine.observe(angleDegrees: 130, at: 1.5)
        // Before drawing, still moving; after drawing, settled immediately even with stale cover report.
        #expect(machine.state(at: 1.55) == .transitioning(.foldMoving))
        machine.observe(panelDrawn: .inner, at: 1.6)
        #expect(machine.state(at: 1.6) == .settled(.inner, basis: .drawn))
        // The outgoing cover can keep drawing after the inner panel; it must not undo the switch.
        machine.observe(panelDrawn: .cover, at: 1.7)
        #expect(machine.state(at: 1.7) == .settled(.inner, basis: .drawn))
        // Both backlights lit while Display.active still says cover: must not bounce back to cover.
        machine.observe(report: report(active: .cover, inactiveBacklight: "activeOn"), at: 2.0)
        #expect(machine.state(at: 2.0) == .settled(.inner, basis: .drawn))
        // Once Display.active flips to inner, normal report tracking takes over seamlessly.
        machine.observe(report: report(active: .inner), at: 3.5)
        #expect(machine.state(at: 3.5) == .settled(.inner, basis: .hinge))
        #expect(machine.state(at: 4.2) == .settled(.inner, basis: .reported))
    }

    @Test("Closing onto a cover that drew mid-sweep confirms at 0°, and a stale inner report never overrides closed")
    func closingConfirmsOnDrawAndNeverStaysInner() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 130, at: 0)
        machine.observe(report: report(active: .inner), at: 0)
        // Mid-sweep at 25°: cover draws, hinge still implies inner → waits for 0°.
        machine.observe(angleDegrees: 25, at: 1.0)
        machine.observe(panelDrawn: .cover, at: 1.1)
        #expect(machine.state(at: 1.1) == .transitioning(.foldMoving))
        // Hinge hits 0°: confirmed immediately without waiting for Display.active.
        machine.observe(angleDegrees: 0, at: 1.3)
        #expect(machine.state(at: 1.3) == .settled(.cover, basis: .drawn))

        // Without any draw, closing still settles on cover after the hinge window, never stale inner.
        var noDraw = IOSLitPanelSettle()
        noDraw.observe(angleDegrees: 130, at: 0)
        noDraw.observe(report: report(active: .inner), at: 0)
        noDraw.observe(angleDegrees: 0, at: 1.0)
        #expect(noDraw.state(at: 1.7) == .settled(.cover, basis: .hinge))
    }

    @Test("A panel draw from before the fold started moving does not confirm the next transition")
    func staleDrawIgnoredAcrossTransitions() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        // Outgoing inner panel draws a blanking frame while resting closed.
        machine.observe(panelDrawn: .inner, at: 2.0)
        #expect(machine.state(at: 2.0) == .settled(.cover, basis: .reported))
        // Later opening: that old draw at t=2.0 must not confirm inner.
        machine.observe(angleDegrees: 130, at: 5.0)
        #expect(machine.state(at: 5.2) == .transitioning(.foldMoving))
        #expect(machine.state(at: 5.7) == .settled(.cover, basis: .reported))
    }

    @Test("Opened to a mid angle, a settled inner report wins over the hinge's hysteresis")
    func midAngleInnerReportWins() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 80, at: 1.0)
        machine.observe(report: report(active: .inner), at: 1.2)
        #expect(machine.state(at: 3.0) == .settled(.inner, basis: .reported))
    }

    @Test("A panel draw stops deciding after its authority window; the report decides again")
    func drawnAuthorityExpires() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 130, at: 1.0)
        machine.observe(panelDrawn: .inner, at: 1.2)
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .drawn))
        #expect(machine.state(at: 6.0) == .settled(.cover, basis: .reported))
    }

    @Test("A quick reversal: the outgoing cover drawing with the hinge open never confirms the close")
    func outgoingDrawDoesNotConfirmReversal() {
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 130, at: 1.0)
        machine.observe(panelDrawn: .inner, at: 1.1)
        machine.observe(panelDrawn: .cover, at: 1.2)
        machine.observe(angleDegrees: 60, at: 1.3)
        machine.observe(angleDegrees: 0, at: 1.4)
        #expect(machine.state(at: 1.4) == .transitioning(.foldMoving))
    }

    @Test("After an upright opening, a stale report of the cover with the inner backlight off keeps the drawn inner panel")
    func staleCoverReportAfterOpeningKeepsDrawnInner() {
        // Measured on iPhone Duo: 1.3 s after the inner panel drew, CoreDevice still
        // reported the cover active with the inner backlight off, then the inner 200 ms later.
        var machine = IOSLitPanelSettle()
        machine.observe(angleDegrees: 0, at: 0)
        machine.observe(report: report(active: .cover), at: 0)
        machine.observe(angleDegrees: 130, at: 1.0)
        machine.observe(panelDrawn: .inner, at: 1.2)
        #expect(machine.state(at: 1.2) == .settled(.inner, basis: .drawn))
        machine.observe(report: report(active: .cover, inactiveBacklight: "off"), at: 2.5)
        #expect(machine.state(at: 2.5) == .settled(.inner, basis: .drawn))
        machine.observe(report: report(active: .inner), at: 2.7)
        #expect(machine.state(at: 2.7) == .settled(.inner, basis: .hinge))
    }

    private func report(
        active: IOSFoldPanel,
        activeBacklight: String = "activeOn",
        inactiveBacklight: String = "activeOn"
    ) -> IOSCoreDeviceDisplayReport {
        // The inactive panel stays `activeOn` at rest on Xcode 27.2; the policy must not care.
        IOSCoreDeviceDisplayReport(displays: [
            panel(.cover, active: active == .cover, backlight: active == .cover ? activeBacklight : inactiveBacklight),
            panel(.inner, active: active == .inner, backlight: active == .inner ? activeBacklight : inactiveBacklight),
        ])
    }

    private func panel(_ role: IOSFoldPanel, active: Bool?, backlight: String) -> IOSCoreDeviceDisplay {
        IOSCoreDeviceDisplay(
            uniqueID: role.rawValue,
            name: role == .cover ? "LCD" : "LCD-1",
            screenID: IOSFoldPanelLayout.iPhoneDuo.screenID(of: role),
            isActive: active,
            backlight: IOSCoreDeviceBacklight(rawValue: backlight),
            isPrimary: role == .cover,
            isIntegrated: true,
            bounds: CGRect(x: 0, y: 0, width: 1398, height: 2034),
            pointScale: 3,
            rotation: .rot0
        )
    }
}

@Suite("CoreDevice virtual-machine control reports")
struct CoreDeviceVirtualMachineControlTests {
    @Test("A hinge report is an OSSerializeBinary dictionary with the angle as a 64-bit double")
    func hingePayloadBytes() throws {
        let bytes = try IOSVirtualMachineControl.hinge(degrees: 90.5).serializedPayload()
        let decoded = try OSSerializeBinaryReader.decode(bytes)

        #expect(decoded.count == 4)
        #expect(decoded["provider"] == .string("com.apple.Virtualization.VirtualMachines"))
        #expect(decoded["source"] == .string("hinge-slider-control"))
        #expect(decoded["type"] == .string("range"))
        #expect(decoded["value"] == .number(bits: 90.5.bitPattern, width: 0x3F))
    }

    /// Locked bytes: a regression here changes what the guest's `OSUnserializeBinary` reads.
    /// Captured from IOKit `IOCFSerialize` (the serializer idb and sim-use ship) on macOS 27.2;
    /// `OSSerializeBinaryReader` above decodes the same bytes independently.
    @Test("Reports serialize to the same bytes on every call")
    func goldenBytes() throws {
        let hinge = "d3000000040000810600000876616c75650000003f0000040000000000805640"
            + "0900000870726f76696465720000000028000009636f6d2e6170706c652e5669727475616c697a6174696f6e"
            + "2e5669727475616c4d616368696e657307000008736f7572636500001400000968696e67652d736c69646572"
            + "2d636f6e74726f6c0500000874797065000000000500008972616e6765000000"
        let landscapeLeft = "d3000000040000810600000876616c75650000000e0000096c616e6473636170652d6c656674000009"
            + "00000870726f76696465720000000028000009636f6d2e6170706c652e5669727475616c697a6174696f6e2e"
            + "5669727475616c4d616368696e657307000008736f7572636500001a0000096f7269656e746174696f6e2d70"
            + "69636b65722d636f6e74726f6c000005000008747970650000000004000089656e756d"
        #expect(hex(try IOSVirtualMachineControl.hinge(degrees: 90).serializedPayload()) == hinge)
        #expect(hex(try IOSVirtualMachineControl.orientation(.landscapeLeft).serializedPayload()) == landscapeLeft)
    }

    private func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test("An orientation report names the picker value", arguments: IOSVirtualMachineOrientation.allCases)
    func orientationPayloadBytes(orientation: IOSVirtualMachineOrientation) throws {
        let bytes = try IOSVirtualMachineControl.orientation(orientation).serializedPayload()
        let decoded = try OSSerializeBinaryReader.decode(bytes)

        #expect(decoded["source"] == .string("orientation-picker-control"))
        #expect(decoded["type"] == .string("enum"))
        #expect(decoded["value"] == .string(orientation.rawValue))
        #expect(["portrait", "pud", "landscape-left", "landscape-right"].contains(orientation.rawValue))
    }

    @Test("The report rides an IndigoVendorDefinedEvent on page 0xFF61 usage 0x5B")
    func vendorEnvelope() throws {
        let control = IOSVirtualMachineControl.hinge(degrees: 3)
        let message = try IOSXPCDictionary(control.message(), path: "m")

        #expect(try message.string("messageType") == "IndigoVendorDefinedEvent")
        #expect(try message.string("featureIdentifier") == "com.apple.coredevice.feature.remote.hid.vendordefined")
        #expect(try message.bool("isBarrier") == false)
        let payload = try message.dictionary("payload")
        for (key, expected) in [("usagePage", UInt64(0xFF61)), ("usage", 0x5B), ("version", 0)] {
            let value = try payload.value(key)
            #expect(xpc_get_type(value) == XPC_TYPE_UINT64)
            #expect(xpc_uint64_get_value(value) == expected)
        }
        let data = try payload.value("data")
        #expect(xpc_get_type(data) == XPC_TYPE_DATA)
        let carried = Data(bytes: try #require(xpc_data_get_bytes_ptr(data)), count: xpc_data_get_length(data))
        #expect(carried == (try control.serializedPayload()))
    }

    @Test("A hinge angle outside 0...180 is refused before anything is sent")
    func invalidAngle() {
        for degrees in [-1, 180.5, .nan, .infinity] {
            #expect(throws: TrailError.self) { try IOSVirtualMachineControl.hinge(degrees: degrees).message() }
        }
    }
}

@Suite("CoreDevice channel, streams and writer")
struct CoreDeviceTransportTests {
    @Test("The writer activates once, then sends each report followed by a barrier")
    func writerActivatesOnce() async throws {
        let channel = FakeCoreDeviceChannel()
        let connects = Mutex(0)
        let writer = IOSVirtualMachineControlWriter(timing: .init(activationTailNanoseconds: 0)) {
            connects.withLock { $0 += 1 }
            return channel
        }

        try await writer.apply(.hinge(degrees: 130))
        try await writer.apply(.orientation(.landscapeLeft))

        #expect(connects.withLock { $0 } == 1)
        #expect(channel.log == ["request:barrier", "send:hinge-slider-control", "request:barrier",
                                "send:orientation-picker-control", "request:barrier"])
    }

    @Test("An unconfirmed report drops the connection; the next report reconnects and re-activates")
    func writerReconnects() async throws {
        let first = FakeCoreDeviceChannel(failRequestsAfter: 1)
        let second = FakeCoreDeviceChannel()
        let channels = Mutex([first, second])
        let writer = IOSVirtualMachineControlWriter(timing: .init(activationTailNanoseconds: 0)) {
            channels.withLock { $0.removeFirst() }
        }

        await #expect(throws: TrailError.self) { try await writer.apply(.hinge(degrees: 10)) }
        #expect(first.cancelled)
        try await writer.apply(.hinge(degrees: 20))
        #expect(second.log == ["request:barrier", "send:hinge-slider-control", "request:barrier"])
    }

    @Test("A stream yields pushes, acknowledges each without cancelling, and ends on the final reply")
    func streamOverFakeChannel() async throws {
        let channel = FakeCoreDeviceChannel()
        let client = client(channel)
        let stream = client.displayReports()
        let request = try #require(channel.streamRequest)
        let sideChannel = try sideChannel(of: request)
        #expect(try IOSXPCDictionary(request, path: "r").string("CoreDevice.actionIdentifier")
            == "com.apple.coredevice.action.displayinfoupdates")

        let push = xpcPushed(channel: sideChannel, elements: [displayOutput(active: "LCD"), displayOutput(active: "LCD-1")])
        channel.deliver(.pushed(push))
        channel.deliver(.finalReply(xpcDictionary([:])))

        var active: [String] = []
        for try await report in stream {
            active += report.integrated.filter { $0.isActive == true }.map(\.name)
        }
        #expect(active == ["LCD", "LCD-1"])
        #expect(channel.acknowledgements == [false])
        #expect(channel.cancelled)
    }

    @Test("A lost connection or an unreadable push ends the stream with an error")
    func streamFailures() async throws {
        let lost = FakeCoreDeviceChannel()
        let lostStream = client(lost).hingeAngles()
        lost.deliver(.connectionLost(interrupted: true))
        await #expect(throws: TrailError.self) { for try await _ in lostStream {} }

        let garbled = FakeCoreDeviceChannel()
        let garbledStream = client(garbled).hingeAngles()
        garbled.deliver(.pushed(xpcPushed(channel: UUID(), elements: [])))
        await #expect(throws: TrailError.self) { for try await _ in garbledStream {} }
        #expect(garbled.acknowledgements.isEmpty)
    }

    @Test("A stream with no first push in time times out")
    func streamSilence() async throws {
        let channel = FakeCoreDeviceChannel()
        var timing = IOSCoreDeviceClient.Timing()
        timing.firstPushTimeoutNanoseconds = 50_000_000
        let stream = client(channel, timing: timing).displayReports()
        let thrown = await #expect(throws: TrailError.self) { for try await _ in stream {} }
        #expect(thrown?.code == .timeout)
    }

    @Test("A read reuses its connection and reconnects after invalidation")
    func readReusesConnection() async throws {
        let channel = FakeCoreDeviceChannel(reply: xpcDictionary(["CoreDevice.output": displayOutput(active: "LCD")]))
        let replacement = FakeCoreDeviceChannel(reply: xpcDictionary(["CoreDevice.output": displayOutput(active: "LCD-1")]))
        let channels = Mutex([channel, replacement])
        let client = IOSCoreDeviceClient(
            deviceIdentifier: "UDID",
            screenMap: IOSCoreDeviceScreenMap(screenIDsByName: ["LCD": 1, "LCD-1": 3]),
            version: { try IOSCoreDeviceVersion("1.2") }
        ) { _ in channels.withLock { $0.removeFirst() } }

        _ = try await client.displayReport()
        let warm = try await client.displayReport()
        #expect(warm.display(screenID: 1)?.isActive == true)
        channel.invalidate()
        let fresh = try await client.displayReport()
        #expect(fresh.display(screenID: 3)?.isActive == true)
        client.close()
        #expect(replacement.cancelled)
    }

    /// The real XPC channel against an in-process anonymous listener standing in for the guest.
    @Test("The XPC connection routes replies, pushes and acknowledgements through real XPC")
    func realXPCRoundTrip() async throws {
        let provider = InProcessStreamProvider()
        let connection = IOSCoreDeviceXPCConnection(
            connection: xpc_connection_create_from_endpoint(provider.endpoint),
            service: "test"
        )
        defer { connection.cancel() }

        let reply = try await connection.request(xpcDictionary(["read": xpc_bool_create(true)]), timeoutNanoseconds: 2_000_000_000)
        #expect(xpc_dictionary_get_bool(reply, "answered"))

        let events = AsyncStream<String>.makeStream()
        connection.stream(xpcDictionary(["stream": xpc_bool_create(true)])) { event in
            switch event {
            case let .pushed(message):
                events.continuation.yield("push:\(xpc_dictionary_get_int64(message, "n"))")
                connection.reply(to: message) { xpc_dictionary_set_bool($0, IOSCoreDeviceWire.cancellationKey, false) }
            case .finalReply:
                events.continuation.yield("final")
                events.continuation.finish()
            case .connectionLost:
                events.continuation.yield("lost")
                events.continuation.finish()
            }
        }
        var seen: [String] = []
        for await event in events.stream { seen.append(event) }
        #expect(seen == ["push:1", "push:2", "final"])
        #expect(provider.acknowledgements == [false, false])
    }

    private func client(_ channel: FakeCoreDeviceChannel, timing: IOSCoreDeviceClient.Timing = .init()) -> IOSCoreDeviceClient {
        IOSCoreDeviceClient(
            deviceIdentifier: "UDID",
            screenMap: IOSCoreDeviceScreenMap(screenIDsByName: ["LCD": 1, "LCD-1": 3]),
            timing: timing,
            version: { try IOSCoreDeviceVersion("1.2") }
        ) { _ in channel }
    }

    private func sideChannel(of request: xpc_object_t) throws -> UUID {
        let raw = try IOSXPCDictionary(request, path: "r").dictionary("CoreDevice.input").dictionary("streamProxy").value("sideChannel")
        return UUID(uuid: UnsafeRawPointer(try #require(xpc_uuid_get_bytes(raw))).load(as: uuid_t.self))
    }

    private func displayOutput(active: String) -> xpc_object_t {
        let displays = ["LCD", "LCD-1"].map { name in
            xpcDictionary([
                "uniqueId": xpc_string_create(name),
                "name": xpc_string_create(name),
                "primary": xpc_bool_create(name == "LCD"),
                "pointScale": xpc_int64_create(3),
                "currentOrientation": xpc_string_create("rot0"),
                "type": xpcDictionary(["integrated": xpcDictionary([:])]),
                "bounds": xpcRect(0, 0, 100, 200),
                "active": xpc_bool_create(name == active),
                "backlightState": xpc_string_create("activeOn"),
            ])
        }
        return xpcDictionary(["current": xpc_bool_create(true), "displays": xpcArray(displays)])
    }
}

/// Scripted channel: records sends and barrier requests, captures a stream's handler so the test
/// delivers its events, and records the acknowledgement of every push.
private final class FakeCoreDeviceChannel: IOSCoreDeviceChannel, @unchecked Sendable {
    private struct State {
        var log: [String] = []
        var acknowledgements: [Bool] = []
        var handler: (@Sendable (IOSCoreDeviceStreamEvent) -> Void)?
        var streamRequest: IOSXPCReply?
        var requests = 0
        var cancelled = false
        var invalidated = false
    }

    private let state = Mutex(State())
    private let failRequestsAfter: Int?
    private let replyObject: IOSXPCReply

    init(failRequestsAfter: Int? = nil, reply: xpc_object_t = xpcDictionary([:])) {
        self.failRequestsAfter = failRequestsAfter
        replyObject = IOSXPCReply(object: reply)
    }

    var log: [String] { state.withLock { $0.log } }
    var acknowledgements: [Bool] { state.withLock { $0.acknowledgements } }
    var cancelled: Bool { state.withLock { $0.cancelled } }
    var streamRequest: xpc_object_t? { state.withLock { $0.streamRequest?.object } }
    var isInvalidated: Bool { state.withLock { $0.invalidated } }

    func invalidate() {
        state.withLock { $0.invalidated = true }
    }

    func request(_ message: xpc_object_t, timeoutNanoseconds: UInt64) async throws -> xpc_object_t {
        let failing = state.withLock { current -> Bool in
            current.requests += 1
            if xpc_dictionary_get_bool(message, "isBarrier") { current.log.append("request:barrier") }
            return failRequestsAfter.map { current.requests > $0 } ?? false
        }
        if failing {
            throw TrailError(code: .timeout, message: "no reply", retryable: true)
        }
        return replyObject.object
    }

    func send(_ message: xpc_object_t) throws {
        let payload = xpc_dictionary_get_value(message, "payload")
        let data = payload.flatMap { xpc_dictionary_get_value($0, "data") }
        let source = data.flatMap { value -> String? in
            let bytes = Data(bytes: xpc_data_get_bytes_ptr(value)!, count: xpc_data_get_length(value))
            guard case let .string(source)? = try? OSSerializeBinaryReader.decode(bytes)["source"] else { return nil }
            return source
        }
        state.withLock { $0.log.append("send:\(source ?? "?")") }
    }

    func stream(_ message: xpc_object_t, events: @escaping @Sendable (IOSCoreDeviceStreamEvent) -> Void) {
        state.withLock { current in
            current.handler = events
            current.streamRequest = IOSXPCReply(object: message)
        }
    }

    func deliver(_ event: IOSCoreDeviceStreamEvent) {
        state.withLock { $0.handler }?(event)
    }

    func reply(to message: xpc_object_t, _ fill: (xpc_object_t) -> Void) {
        let reply = xpc_dictionary_create(nil, nil, 0)
        fill(reply)
        state.withLock { $0.acknowledgements.append(xpc_dictionary_get_bool(reply, IOSCoreDeviceWire.cancellationKey)) }
    }

    func cancel() {
        state.withLock {
            $0.cancelled = true
            $0.invalidated = true
        }
    }
}

/// An anonymous XPC listener in this process: answers `read` requests, and answers a `stream`
/// request with two pushes (each awaiting acknowledgement) and then the final reply.
private final class InProcessStreamProvider: @unchecked Sendable {
    private let listener: xpc_connection_t
    private let queue = DispatchQueue(label: "test.coredevice.provider")
    private final class Recorded: Sendable {
        let values = Mutex<[Bool]>([])
    }

    private let recorded = Recorded()
    let endpoint: xpc_endpoint_t

    var acknowledgements: [Bool] { recorded.values.withLock { $0 } }

    init() {
        listener = xpc_connection_create(nil, queue)
        endpoint = xpc_endpoint_create(listener)
        xpc_connection_set_event_handler(listener) { [queue, recorded] peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_target_queue(peer, queue)
            xpc_connection_set_event_handler(peer) { message in
                guard xpc_get_type(message) == XPC_TYPE_DICTIONARY else { return }
                guard let reply = xpc_dictionary_create_reply(message) else { return }
                if xpc_dictionary_get_bool(message, "read") {
                    xpc_dictionary_set_bool(reply, "answered", true)
                    xpc_connection_send_message(peer, reply)
                    return
                }
                func push(_ number: Int64, then: @escaping () -> Void) {
                    let event = xpc_dictionary_create(nil, nil, 0)
                    xpc_dictionary_set_int64(event, "n", number)
                    xpc_connection_send_message_with_reply(peer, event, queue) { ack in
                        recorded.values.withLock { $0.append(xpc_dictionary_get_bool(ack, IOSCoreDeviceWire.cancellationKey)) }
                        then()
                    }
                }
                push(1) { push(2) { xpc_connection_send_message(peer, reply) } }
            }
            xpc_connection_resume(peer)
        }
        xpc_connection_resume(listener)
    }

    deinit {
        xpc_connection_cancel(listener)
    }
}

/// Independent reader of XNU's `OSSerializeBinary` format (`libkern/c++/OSSerializeBinary.cpp`):
/// signature `0x000000D3`, then little-endian 32-bit headers `end(1) | type(7) | length(24)`,
/// payloads padded to 4 bytes. Verifies what IOKit's serializer put on the wire, byte by byte.
enum OSSerializeBinaryReader {
    enum Value: Equatable {
        case string(String)
        case number(bits: UInt64, width: UInt32)
    }

    struct Malformed: Error {}

    private static let dictionary: UInt32 = 0x01
    private static let number: UInt32 = 0x04
    private static let symbol: UInt32 = 0x08
    private static let string: UInt32 = 0x09

    static func decode(_ data: Data) throws -> [String: Value] {
        var cursor = Cursor(bytes: [UInt8](data))
        guard try cursor.word() == 0x0000_00D3 else { throw Malformed() }
        let root = try cursor.word()
        guard (root >> 24) & 0x7F == dictionary else { throw Malformed() }
        let count = root & 0x00FF_FFFF
        var result: [String: Value] = [:]
        for index in 0 ..< count {
            let keyHeader = try cursor.word()
            guard (keyHeader >> 24) & 0x7F == symbol else { throw Malformed() }
            var key = try cursor.text(length: Int(keyHeader & 0x00FF_FFFF))
            guard key.last == "\0" else { throw Malformed() }
            key.removeLast()
            let valueHeader = try cursor.word()
            let isLast = valueHeader & 0x8000_0000 != 0
            guard isLast == (index == count - 1) else { throw Malformed() }
            switch (valueHeader >> 24) & 0x7F {
            case string:
                result[key] = .string(try cursor.text(length: Int(valueHeader & 0x00FF_FFFF)))
            case number:
                let low = UInt64(try cursor.word())
                let high = UInt64(try cursor.word())
                result[key] = .number(bits: high << 32 | low, width: valueHeader & 0x00FF_FFFF)
            default:
                throw Malformed()
            }
        }
        guard cursor.atEnd else { throw Malformed() }
        return result
    }

    private struct Cursor {
        let bytes: [UInt8]
        var offset = 0

        var atEnd: Bool { offset == bytes.count }

        mutating func word() throws -> UInt32 {
            guard offset + 4 <= bytes.count else { throw Malformed() }
            defer { offset += 4 }
            return bytes[offset ..< offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }

        mutating func text(length: Int) throws -> String {
            let padded = (length + 3) & ~3
            guard offset + padded <= bytes.count else { throw Malformed() }
            defer { offset += padded }
            guard let text = String(bytes: bytes[offset ..< offset + length], encoding: .utf8) else { throw Malformed() }
            return text
        }
    }
}
