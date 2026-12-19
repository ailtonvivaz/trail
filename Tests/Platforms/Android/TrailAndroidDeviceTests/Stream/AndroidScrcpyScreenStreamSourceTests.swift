import Darwin
import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidDevice

@Suite("R6-G Android scrcpy screen stream source", .serialized)
struct AndroidScrcpyScreenStreamSourceTests {
    @Test("Startup deadline terminates a missing video socket and cleans owned resources")
    func boundedSocketAccept() async throws {
        let clock = FakeRuntimeClock(now: 1_000)
        let listener = TestNeverAcceptingScrcpyListener()
        let process = TestScrcpyProcess()
        let callbacks = TestScrcpyCallbacks()
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            sessionID: 0x01AB_CDEF,
            artifactProvider: {
                AndroidScrcpyServerArtifact(
                    fileURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar")
                )
            },
            startupTimeoutNanoseconds: 100,
            clock: clock,
            tunnelFactory: { _, _ in listener },
            processFactory: { _ in process }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        await listener.waitUntilAcceptRequested()
        await clock.waitForPendingSleeps(1)
        clock.advance(by: 100)

        try await eventually { callbacks.terminal != nil }
        #expect(callbacks.terminal?.code == .timeout)
        #expect((await source.stop()).resourceAbsenceProven)
        #expect(await listener.closeCount == 1)
        #expect(await process.stopCount == 1)
    }

    @Test("Process exit fails socket bootstrap before its deadline")
    func processExitBeforeSockets() async throws {
        let clock = FakeRuntimeClock(now: 2_000)
        let listener = TestNeverAcceptingScrcpyListener()
        let process = TestScrcpyProcess()
        let callbacks = TestScrcpyCallbacks()
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            sessionID: 0x01AB_CDEF,
            artifactProvider: {
                AndroidScrcpyServerArtifact(
                    fileURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar")
                )
            },
            startupTimeoutNanoseconds: 1_000_000,
            clock: clock,
            tunnelFactory: { _, _ in listener },
            processFactory: { _ in process }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        await listener.waitUntilAcceptRequested()
        await process.exit()

        try await eventually { callbacks.terminal != nil }
        #expect(callbacks.terminal?.code == .hostTransportUnavailable)
        #expect(clock.now() == 2_000)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("NIO inbox requests one read at a time and drains bounded remainder first")
    func demandDrivenNIORead() async throws {
        let inbox = NIOAndroidScrcpySocketInbox(maximumBufferedBytes: 8)
        let networkReads = TestIntegerProbe()
        let first = Task {
            try await inbox.read(maximumBytes: 4) { _ = networkReads.increment() }
        }
        try await eventually { networkReads.value == 1 }
        #expect(inbox.push(Data([1, 2, 3, 4, 5, 6])))
        #expect(try await first.value == Data([1, 2, 3, 4]))

        let buffered = try await inbox.read(maximumBytes: 4) { _ = networkReads.increment() }
        #expect(buffered == Data([5, 6]))
        #expect(networkReads.value == 1)

        let next = Task {
            try await inbox.read(maximumBytes: 4) { _ = networkReads.increment() }
        }
        try await eventually { networkReads.value == 2 }
        #expect(inbox.push(Data([7])))
        #expect(try await next.value == Data([7]))
        #expect(!inbox.push(Data(repeating: 8, count: 9)))
    }

    @Test("Through the adb server: refused until the server listens, video confirmed by its byte, then control")
    func adbTunnelStartup() async throws {
        let ordering = TestStringProbe()
        let callbacks = TestScrcpyCallbacks()
        let stream = Self.metadata(name: "Pixel")
            + Self.session(width: 1_080, height: 2_400)
            + Self.packet(flag: 0x40, timestamp: 1, payload: Self.decoderConfigurationAnnexB())
            + Self.packet(flag: 0x20, timestamp: 2, payload: Data([0, 0, 0, 1, 0x65, 0x80]))
        let adb = try FakeADBServer(videoBytes: stream, refusals: 2)
        defer { adb.stop() }
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: "/sdk/adb",
            serial: "TESTSERIAL01",
            sessionID: 0x01AB_CDEF,
            artifactProvider: {
                AndroidScrcpyServerArtifact(
                    fileURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar")
                )
            },
            startupTimeoutNanoseconds: 5_000_000_000,
            tunnelFactory: { serial, socketName in
                ADBAndroidScrcpyTunnel(serial: serial, socketName: socketName, port: Int(adb.port))
            },
            processFactory: { _ in TestScrcpyProcess() }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { event in
                if case let .packet(packet) = event {
                    if adb.consumeResetVideo() { ordering.record("reset") }
                    ordering.record(packet.kind == .configuration ? "configuration" : "keyframe")
                }
                callbacks.emit(event)
            },
            onTerminal: { callbacks.terminate($0) }
        )

        try await eventually(timeout: .seconds(5)) { callbacks.events.count == 2 || callbacks.terminal != nil }
        #expect(callbacks.terminal == nil, "\(String(describing: callbacks.terminal))")
        // Two refused opens, then the video socket, then control; every one bound to the device.
        #expect(adb.services == [
            "host:transport:TESTSERIAL01", "localabstract:scrcpy_01abcdef",
            "host:transport:TESTSERIAL01", "localabstract:scrcpy_01abcdef",
            "host:transport:TESTSERIAL01", "localabstract:scrcpy_01abcdef",
            "host:transport:TESTSERIAL01", "localabstract:scrcpy_01abcdef",
        ])

        source.requestKeyframe()
        try await eventually {
            if adb.consumeResetVideo() { ordering.record("reset") }
            return ordering.values.contains("reset") || callbacks.terminal != nil
        }
        #expect(ordering.values.prefix(3) == ["configuration", "keyframe", "reset"])
        #expect(callbacks.terminal == nil, "\(String(describing: callbacks.terminal))")
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("A suspended RESET_VIDEO write never blocks startup config and IDR ingestion")
    func suspendedResetDoesNotBlockVideoIngestion() async throws {
        let video = TestScrcpySocket()
        let control = TestDeferredWriteScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let callbacks = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: process)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        source.requestKeyframe()
        await video.enqueue(
            Self.metadata(name: "Pixel")
                + Self.session(width: 1_080, height: 2_400)
                + Self.packet(
                    flag: 0x40,
                    timestamp: 1,
                    payload: Self.decoderConfigurationAnnexB()
                )
                + Self.packet(
                    flag: 0x20,
                    timestamp: 2,
                    payload: Data([0, 0, 0, 1, 0x65, 0x80])
                )
        )

        try await eventually { callbacks.events.count == 2 }
        #expect(callbacks.events.count == 2)
        #expect(!(await control.hasWriteRequest))

        source.requestKeyframe()
        try await control.waitUntilWriteRequested()
        await video.enqueue(
            Self.packet(
                flag: 0x40,
                timestamp: 3,
                payload: Self.decoderConfigurationAnnexB()
            )
                + Self.packet(
                    flag: 0x20,
                    timestamp: 4,
                    payload: Data([0, 0, 0, 1, 0x65, 0x80])
                )
        )
        try await eventually { callbacks.events.count == 4 }

        await control.releaseWrite()
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("A RESET_VIDEO write deadline closes control and terminates with a retryable timeout")
    func resetVideoWriteTimeout() async throws {
        let video = TestScrcpySocket()
        let control = TestDeferredWriteScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let callbacks = TestScrcpyCallbacks()
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            sessionID: 0x01AB_CDEF,
            artifactProvider: {
                AndroidScrcpyServerArtifact(
                    fileURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar")
                )
            },
            resetVideoTimeoutNanoseconds: 20_000_000,
            tunnelFactory: { _, _ in listener },
            processFactory: { _ in process }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        source.requestKeyframe()
        await video.enqueue(
            Self.metadata(name: "Pixel")
                + Self.session(width: 1_080, height: 2_400)
                + Self.packet(
                    flag: 0x40,
                    timestamp: 1,
                    payload: Self.decoderConfigurationAnnexB()
                )
                + Self.packet(
                    flag: 0x20,
                    timestamp: 2,
                    payload: Data([0, 0, 0, 1, 0x65, 0x80])
                )
        )

        try await eventually { callbacks.events.count == 2 }
        #expect(!(await control.hasWriteRequest))
        source.requestKeyframe()
        try await control.waitUntilWriteRequested()
        try await eventually { callbacks.terminal != nil }
        #expect(callbacks.events.count == 2)
        #expect(callbacks.terminal?.code == .timeout)
        #expect(callbacks.terminal?.retryable == true)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("Bootstraps lazily on an ephemeral listener and preserves parser order")
    func lazyBootstrapAndOrderedPackets() async throws {
        let ordering = TestStringProbe()
        let video = TestScrcpySocket()
        let control = TestScrcpySocket(onWrite: { ordering.record("reset") })
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let probe = TestScrcpyProbe()
        let events = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: process, probe: probe)

        #expect(probe.artifactRequestCount == 0)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: {
                ordering.record("packet")
                events.emit($0)
            },
            onTerminal: { events.terminate($0) }
        )
        source.requestKeyframe()
        try await eventually { await listener.acceptCount == 2 }
        await Task.yield()
        #expect(await control.writes.isEmpty)

        await video.enqueue(
            Self.metadata(name: "Pixel")
                + Self.session(width: 1_080, height: 2_400)
                + Self.packet(
                    flag: 0x40,
                    timestamp: 1,
                    payload: Self.decoderConfigurationAnnexB()
                )
                + Self.packet(
                    flag: 0x20,
                    timestamp: 2,
                    payload: Data([0, 0, 0, 1, 0x65, 0x80])
                )
        )

        try await eventually {
            let writeCount = await control.writes.count
            return events.events.count == 2 && writeCount == 0
        }
        #expect(probe.artifactRequestCount == 1)
        #expect(probe.listenerBindings == [.init(serial: "emulator-5554", socketName: "scrcpy_01abcdef")])
        #expect(await control.writes.isEmpty)
        #expect(ordering.values.prefix(2) == ["packet", "packet"])

        source.requestKeyframe()
        try await eventually { await control.writes.count == 1 }
        #expect(await control.writes == [AndroidScrcpyProtocol.resetVideoControlMessage])

        let observed = events.events
        guard case let .packet(configuration) = observed[0],
              case let .packet(keyframe) = observed[1]
        else {
            Issue.record("Expected ordered configuration and keyframe packets.")
            return
        }
        #expect(configuration.kind == .configuration)
        #expect(keyframe.kind == .keyframe)
        #expect(configuration.format == .avcc)
        #expect(keyframe.format == .avcc)
        #expect(configuration.payload == Self.decoderConfigurationAVCC())
        #expect(keyframe.payload == Data([0, 0, 0, 2, 0x65, 0x80]))
        let declared = try Self.declaredGeometry()
        let expectedPixelSize = try ScreenPixelSize(width: 1_080, height: 2_400)
        #expect(configuration.geometry.viewportInScreenPoints == declared.viewportInScreenPoints)
        #expect(configuration.geometry.pixelSize == expectedPixelSize)
        #expect(configuration.geometry.scale == 3)

        let first = await source.stop()
        let second = await source.stop()
        #expect(first.resourceAbsenceProven)
        #expect(second == first)
        #expect(await process.stopCount == 1)
        #expect(await listener.closeCount == 1)
        #expect(await video.closeCount == 1)
        #expect(await control.closeCount == 1)
    }

    @Test("Input waits for the control socket and the video size, then writes whole messages in order")
    func controlChannelWritesInput() async throws {
        let video = TestScrcpySocket()
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let probe = TestScrcpyProbe()
        let events = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: process, probe: probe)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { events.emit($0) },
            onTerminal: { events.terminate($0) }
        )
        let pending = Task { try await source.controlTarget() }
        try await eventually { await listener.acceptCount == 2 }
        // Connected but no session packet yet: the frame size is unknown, so no target.
        await video.enqueue(Self.metadata(name: "Pixel") + Self.session(width: 720, height: 1_600))

        let target = try await pending.value
        #expect(target.videoPixelSize == (try ScreenPixelSize(width: 720, height: 1_600)))
        try await target.send([
            try AndroidScrcpyControlMessage.keycode(action: .down, keycode: .home).encoded(),
            try AndroidScrcpyControlMessage.text("42").encoded(),
        ])
        #expect(await control.writes == [
            try AndroidScrcpyControlMessage.keycode(action: .down, keycode: .home).encoded(),
            try AndroidScrcpyControlMessage.text("42").encoded(),
        ])

        _ = await source.stop()
        await #expect(throws: TrailError.self) { _ = try await source.controlTarget() }
    }

    @Test("Missing visual sampler is an honest typed terminal")
    func missingVisualSampler() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400),
        ])
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let events = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: process)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { events.emit($0) },
            onTerminal: { events.terminate($0) }
        )
        try await eventually { await listener.acceptCount == 2 }

        source.requestVisualSample()
        try await eventually { events.terminal != nil }
        #expect(events.terminal?.code == .capabilityUnavailable)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("Visual request before session geometry is retained and coalesced")
    func visualRequestBeforeGeometry() async throws {
        let video = TestScrcpySocket()
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let events = TestScrcpyCallbacks()
        let source = Self.source(
            listener: listener,
            process: process,
            visualSampler: { geometry in
                AndroidScreenStreamVisualFrame(
                    capturedAtMonotonicNanoseconds: 99,
                    geometry: geometry,
                    luma: Data(repeating: 7, count: VisualObservationLimits.sampleByteCount)
                )
            }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { events.emit($0) },
            onTerminal: { events.terminate($0) }
        )
        source.requestVisualSample()
        source.requestVisualSample()
        #expect(events.events.isEmpty)

        await video.enqueue(
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400)
        )
        try await eventually {
            events.events.contains { if case .visual = $0 { true } else { false } }
        }
        #expect(events.events.filter { if case .visual = $0 { true } else { false } }.count == 1)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("Full-size visual capture emits downscaled video geometry on one callback queue")
    func fullCaptureAndEncodedEmissionGeometry() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel")
                + Self.session(width: 540, height: 1_200)
                + Self.packet(
                    flag: 0x20,
                    timestamp: 1,
                    payload: Data([0, 0, 0, 1, 0x65, 0x80])
                ),
        ])
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let sampledGeometry = TestGeometryProbe()
        let callbacks = TestSerializedScrcpyCallbacks()
        let source = Self.source(
            listener: listener,
            process: process,
            visualSampler: { geometry in
                sampledGeometry.record(geometry)
                try await Task.sleep(for: .milliseconds(5))
                return AndroidScreenStreamVisualFrame(
                    capturedAtMonotonicNanoseconds: 100,
                    geometry: geometry,
                    luma: Data(repeating: 9, count: VisualObservationLimits.sampleByteCount)
                )
            }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        source.requestVisualSample()

        try await eventually { callbacks.events.count == 2 }
        let declared = try Self.declaredGeometry()
        #expect(sampledGeometry.values == [declared])
        #expect(callbacks.maximumConcurrentCallbacks == 1)
        guard let packet = callbacks.events.compactMap({ event -> AndroidScreenStreamPacket? in
            if case let .packet(packet) = event { return packet }
            return nil
        }).single,
            let visual = callbacks.events.compactMap({ event -> AndroidScreenStreamVisualFrame? in
                if case let .visual(frame) = event { return frame }
                return nil
            }).single
        else {
            Issue.record("Expected one encoded packet and one visual frame.")
            return
        }
        let encodedPixels = try ScreenPixelSize(width: 540, height: 1_200)
        #expect(packet.geometry.pixelSize == encodedPixels)
        #expect(packet.geometry.scale == 1.5)
        #expect(visual.geometry == packet.geometry)
        #expect(visual.geometry != declared)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("A visual request reentered from callback produces the next fresh sample")
    func reentrantVisualRequest() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400),
        ])
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let sampleCount = TestIntegerProbe()
        let callbacks = TestScrcpyCallbacks()
        let holder = TestScrcpySourceHolder()
        let source = Self.source(
            listener: listener,
            process: process,
            visualSampler: { geometry in
                let value = sampleCount.increment()
                return AndroidScreenStreamVisualFrame(
                    capturedAtMonotonicNanoseconds: UInt64(value),
                    geometry: geometry,
                    luma: Data(
                        repeating: UInt8(value),
                        count: VisualObservationLimits.sampleByteCount
                    )
                )
            }
        )
        holder.source = source
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { event in
                callbacks.emit(event)
                if callbacks.visualCount == 1 { holder.source?.requestVisualSample() }
            },
            onTerminal: { callbacks.terminate($0) }
        )
        source.requestVisualSample()

        try await eventually { callbacks.visualCount == 2 }
        #expect(sampleCount.value == 2)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("Stop cancels and awaits an in-flight visual capture")
    func stopAwaitsVisualCapture() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400),
        ])
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess()
        let sampler = TestDeferredVisualSampler()
        let stopCompleted = TestBooleanProbe()
        let source = Self.source(
            listener: listener,
            process: process,
            visualSampler: { try await sampler.sample(geometry: $0) }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { _ in },
            onTerminal: { _ in }
        )
        source.requestVisualSample()
        await sampler.waitUntilRequested()

        let teardown = Task {
            let report = await source.stop()
            stopCompleted.value = true
            return report
        }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!stopCompleted.value)
        try await eventually { await sampler.wasCancelled }
        await sampler.release()
        #expect((await teardown.value).resourceAbsenceProven)
        #expect(stopCompleted.value)
    }

    @Test("Teardown reports every resource whose absence is not proven")
    func teardownFailures() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400),
        ])
        let control = TestScrcpySocket(closeSucceeds: false)
        let listener = TestScrcpyListener(sockets: [video, control])
        let process = TestScrcpyProcess(report: AndroidScrcpyCleanupReport(
            processTerminated: false,
            guestProcessAbsent: false,
            issues: [.init(operation: "remove_artifact", cause: "still present")]
        ))
        let source = Self.source(listener: listener, process: process)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { _ in },
            onTerminal: { _ in }
        )
        try await eventually { await listener.acceptCount == 2 }

        let report = await source.stop()
        #expect(!report.resourceAbsenceProven)
        #expect(Set(report.failures.map(\.resource)) == [
            "android-scrcpy-control-socket",
            "android-scrcpy-guest-process",
            "android-scrcpy-process",
            "android-scrcpy-remove_artifact",
        ])
    }

    @Test("A resource acquired after cancellation contributes to final absence proof")
    func lateListenerAcquisitionFailure() async throws {
        let listener = TestScrcpyListener(sockets: [],
            closeSucceeds: false
        )
        let deferred = TestDeferredListenerFactory(listener: listener)
        let process = TestScrcpyProcess()
        let source = Self.source(
            listener: listener,
            process: process,
            tunnelFactory: { _, _ in try await deferred.make() }
        )
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { _ in },
            onTerminal: { _ in }
        )
        await deferred.waitUntilRequested()

        // Stop while the tunnel factory is still suspended. An audit now would miss the tunnel.
        let pending = await source.stop()
        #expect(!pending.resourceAbsenceProven)
        #expect(pending.failures.contains { $0.resource == "android-scrcpy-startup-operation" })
        #expect(!(await source.recoverAbsence(guestSerial: nil)).resourceAbsenceProven)
        #expect(await process.recoverCount == 0)
        await deferred.release()
        try await eventually {
            let report = await source.stop()
            return !report.failures.contains { $0.resource == "android-scrcpy-startup-operation" }
        }
        let report = await source.stop()
        #expect(!report.resourceAbsenceProven)
        #expect(report.failures.map { $0.resource }.contains("android-scrcpy-tunnel"))
        #expect(await listener.closeCount == 1)
        #expect(!(await source.recoverAbsence(guestSerial: nil)).resourceAbsenceProven)
        #expect(await listener.closeCount == 2)
    }

    @Test("Absence recovery retries inconclusive process audits and caches success")
    func retryableAbsenceRecovery() async throws {
        let video = TestScrcpySocket(reads: [
            Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400),
        ])
        let control = TestScrcpySocket()
        let listener = TestScrcpyListener(sockets: [video, control])
        let failed = AndroidScrcpyCleanupReport(
            processTerminated: true,
            guestProcessAbsent: false,
            remoteArtifactAbsent: true,
            issues: []
        )
        let recovered = AndroidScrcpyCleanupReport(
            processTerminated: true,
            guestProcessAbsent: true,
            remoteArtifactAbsent: true,
            issues: []
        )
        let process = TestScrcpyProcess(
            report: failed,
            recoveryReports: [failed, recovered]
        )
        let source = Self.source(listener: listener, process: process)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { _ in },
            onTerminal: { _ in }
        )
        try await eventually { await listener.acceptCount == 2 }

        #expect(!(await source.stop()).resourceAbsenceProven)
        #expect(!(await source.recoverAbsence(guestSerial: nil)).resourceAbsenceProven)
        #expect((await source.recoverAbsence(guestSerial: nil)).resourceAbsenceProven)
        #expect((await source.recoverAbsence(guestSerial: nil)).resourceAbsenceProven)
        #expect(await process.recoverCount == 2)
    }

    private static func source(
        listener: TestScrcpyListener,
        process: TestScrcpyProcess,
        probe: TestScrcpyProbe = TestScrcpyProbe(),
        visualSampler: AndroidScrcpyVisualSampler? = nil,
        liveGeometryResolver: AndroidScrcpyLiveGeometryResolver? = nil,
        tunnelFactory: AndroidScrcpyTunnelFactory? = nil
    ) -> AndroidScrcpyScreenStreamSource {
        let resolvedTunnelFactory: AndroidScrcpyTunnelFactory = tunnelFactory ?? {
            serial, socketName in
            probe.recordBinding(serial: serial, socketName: socketName)
            return listener
        }
        return AndroidScrcpyScreenStreamSource(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            sessionID: 0x01AB_CDEF,
            artifactProvider: {
                probe.recordArtifactRequest()
                return AndroidScrcpyServerArtifact(
                    fileURL: URL(fileURLWithPath: "/cache/scrcpy-server-v5.0.1.jar")
                )
            },
            visualSampler: visualSampler,
            liveGeometryResolver: liveGeometryResolver,
            tunnelFactory: resolvedTunnelFactory,
            processFactory: { configuration in
                probe.record(configuration: configuration)
                return process
            }
        )
    }

    private static func declaredGeometry() throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 360, height: 800),
            pixelSize: ScreenPixelSize(width: 1_080, height: 2_400),
            scale: 3
        )
    }

    private static func metadata(name: String) -> Data {
        var result = Data(name.utf8)
        result.append(Data(repeating: 0, count: 64 - result.count))
        result.append(Data("h264".utf8))
        return result
    }

    private static func session(width: UInt32, height: UInt32) -> Data {
        var result = Data([0x80, 0, 0, 0])
        append(width, to: &result)
        append(height, to: &result)
        return result
    }

    private static func packet(flag: UInt8, timestamp: UInt64, payload: Data) -> Data {
        var flagged = timestamp
        if flag == 0x40 { flagged |= 0x4000_0000_0000_0000 }
        if flag == 0x20 { flagged |= 0x2000_0000_0000_0000 }
        var result = Data()
        for shift in stride(from: 56, through: 0, by: -8) {
            result.append(UInt8((flagged >> UInt64(shift)) & 0xFF))
        }
        append(UInt32(payload.count), to: &result)
        result.append(payload)
        return result
    }

    private static func decoderConfigurationAnnexB() -> Data {
        Data([
            0, 0, 0, 1, 0x67, 0x42, 0, 0x1E, 0x80,
            0, 0, 1, 0x68, 0x80,
        ])
    }

    private static func decoderConfigurationAVCC() -> Data {
        Data([
            1, 0x42, 0, 0x1E, 0xFF, 0xE1,
            0, 5, 0x67, 0x42, 0, 0x1E, 0x80,
            1, 0, 2, 0x68, 0x80,
        ])
    }

    private static func append(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

private final class TestScrcpyProbe: Sendable {
    struct Binding: Sendable, Equatable { let serial: String; let socketName: String }
    private struct State {
        var artifactRequests = 0
        var bindings: [Binding] = []
        var configurations: [AndroidScrcpyLaunchConfiguration] = []
    }
    private let state = Mutex(State())

    var artifactRequestCount: Int { state.withLock { $0.artifactRequests } }
    var listenerBindings: [Binding] { state.withLock { $0.bindings } }
    func recordArtifactRequest() { state.withLock { $0.artifactRequests += 1 } }
    func recordBinding(serial: String, socketName: String) {
        state.withLock { $0.bindings.append(.init(serial: serial, socketName: socketName)) }
    }
    func record(configuration: AndroidScrcpyLaunchConfiguration) {
        state.withLock { $0.configurations.append(configuration) }
    }
}

private final class TestScrcpyCallbacks: Sendable {
    private struct State {
        var events: [AndroidScreenStreamSourceEvent] = []
        var terminal: TrailError?
    }
    private let state = Mutex(State())
    var events: [AndroidScreenStreamSourceEvent] { state.withLock { $0.events } }
    var visualCount: Int {
        state.withLock { state in
            state.events.count { if case .visual = $0 { true } else { false } }
        }
    }
    var terminal: TrailError? { state.withLock { $0.terminal } }
    func emit(_ event: AndroidScreenStreamSourceEvent) { state.withLock { $0.events.append(event) } }
    func terminate(_ error: TrailError) { state.withLock { $0.terminal = error } }
}

private final class TestIntegerProbe: Sendable {
    private let storage = Mutex(0)
    var value: Int { storage.withLock { $0 } }
    func increment() -> Int {
        storage.withLock {
            $0 += 1
            return $0
        }
    }
}

private final class TestStringProbe: Sendable {
    private let storage = Mutex<[String]>([])
    var values: [String] { storage.withLock { $0 } }
    func record(_ value: String) { storage.withLock { $0.append(value) } }
}

private final class TestBooleanProbe: Sendable {
    private let storage = Mutex(false)
    var value: Bool {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

private actor TestDeferredVisualSampler {
    private var requested = false
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false

    func sample(geometry: ScreenGeometry) async throws -> AndroidScreenStreamVisualFrame {
        requested = true
        let waiters = requestWaiters
        requestWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { releaseContinuation = $0 }
        } onCancel: {
            Task { await self.recordCancellation() }
        }
        return AndroidScreenStreamVisualFrame(
            capturedAtMonotonicNanoseconds: 101,
            geometry: geometry,
            luma: Data(repeating: 1, count: VisualObservationLimits.sampleByteCount)
        )
    }

    func waitUntilRequested() async {
        if requested { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }

    private func recordCancellation() { wasCancelled = true }
}

private final class TestScrcpySourceHolder: Sendable {
    private let storage = Mutex<AndroidScrcpyScreenStreamSource?>(nil)
    var source: AndroidScrcpyScreenStreamSource? {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}


private final class TestGeometryProbe: Sendable {
    private let storage = Mutex<[ScreenGeometry]>([])
    var values: [ScreenGeometry] { storage.withLock { $0 } }
    func record(_ geometry: ScreenGeometry) { storage.withLock { $0.append(geometry) } }
}

private final class TestSerializedScrcpyCallbacks: Sendable {
    private struct State {
        var active = 0
        var maximumActive = 0
        var events: [AndroidScreenStreamSourceEvent] = []
        var terminal: TrailError?
    }
    private let state = Mutex(State())

    var events: [AndroidScreenStreamSourceEvent] { state.withLock { $0.events } }
    var maximumConcurrentCallbacks: Int { state.withLock { $0.maximumActive } }

    func emit(_ event: AndroidScreenStreamSourceEvent) {
        state.withLock {
            $0.active += 1
            $0.maximumActive = max($0.maximumActive, $0.active)
        }
        Thread.sleep(forTimeInterval: 0.04)
        state.withLock {
            $0.events.append(event)
            $0.active -= 1
        }
    }

    func terminate(_ error: TrailError) {
        state.withLock {
            $0.active += 1
            $0.maximumActive = max($0.maximumActive, $0.active)
        }
        Thread.sleep(forTimeInterval: 0.04)
        state.withLock {
            $0.terminal = error
            $0.active -= 1
        }
    }
}

private actor TestScrcpyListener: AndroidScrcpyTunnel {
    private var sockets: [any AndroidScrcpyStreamSocket]
    private let closeSucceeds: Bool
    private(set) var acceptCount = 0
    private(set) var closeCount = 0

    init(
        sockets: [any AndroidScrcpyStreamSocket],
        closeSucceeds: Bool = true
    ) {
        self.sockets = sockets
        self.closeSucceeds = closeSucceeds
    }

    func connect() throws -> any AndroidScrcpyStreamSocket {
        acceptCount += 1
        guard !sockets.isEmpty else { throw TestScrcpyError.noSocket }
        return sockets.removeFirst()
    }

    func close() -> Bool {
        closeCount += 1
        return closeSucceeds
    }
}

private actor TestNeverAcceptingScrcpyListener: AndroidScrcpyTunnel {
    private var acceptContinuation: CheckedContinuation<any AndroidScrcpyStreamSocket, any Error>?
    private var acceptRequested = false
    private var acceptWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var closeCount = 0

    init() {}

    func connect() async throws -> any AndroidScrcpyStreamSocket {
        acceptRequested = true
        let waiters = acceptWaiters
        acceptWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        return try await withCheckedThrowingContinuation { acceptContinuation = $0 }
    }

    func close() -> Bool {
        closeCount += 1
        acceptContinuation?.resume(throwing: TestScrcpyError.noSocket)
        acceptContinuation = nil
        return true
    }

    func waitUntilAcceptRequested() async {
        if acceptRequested { return }
        await withCheckedContinuation { acceptWaiters.append($0) }
    }
}

private actor TestDeferredListenerFactory {
    private let listener: TestScrcpyListener
    private var requested = false
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    init(listener: TestScrcpyListener) { self.listener = listener }

    func make() async throws -> any AndroidScrcpyTunnel {
        requested = true
        let waiters = requestWaiters
        requestWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
        return listener
    }

    func waitUntilRequested() async {
        if requested { return }
        await withCheckedContinuation { requestWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor TestScrcpySocket: AndroidScrcpyStreamSocket {
    private var reads: [Data]
    private var waiter: CheckedContinuation<Data, any Error>?
    private let closeSucceeds: Bool
    private let onWrite: @Sendable () -> Void
    private(set) var writes: [Data] = []
    private(set) var closeCount = 0

    init(
        reads: [Data] = [],
        closeSucceeds: Bool = true,
        onWrite: @escaping @Sendable () -> Void = {}
    ) {
        self.reads = reads
        self.closeSucceeds = closeSucceeds
        self.onWrite = onWrite
    }

    func read(maximumBytes: Int) async throws -> Data {
        if !reads.isEmpty {
            let data = reads.removeFirst()
            if data.count <= maximumBytes { return data }
            reads.insert(Data(data.dropFirst(maximumBytes)), at: 0)
            return Data(data.prefix(maximumBytes))
        }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func write(_ data: Data) {
        writes.append(data)
        onWrite()
    }

    func enqueue(_ data: Data) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            reads.append(data)
        }
    }

    func close() -> Bool {
        closeCount += 1
        waiter?.resume(returning: Data())
        waiter = nil
        return closeSucceeds
    }
}

private actor TestDeferredWriteScrcpySocket: AndroidScrcpyStreamSocket {
    private var readContinuation: CheckedContinuation<Data, any Error>?
    private var writeRequested = false
    private var writeWaiters: [CheckedContinuation<Void, Never>] = []
    private var writeContinuation: CheckedContinuation<Void, Never>?
    private var closed = false

    var hasWriteRequest: Bool { writeRequested }

    func read(maximumBytes: Int) async throws -> Data {
        guard !closed else { return Data() }
        return try await withCheckedThrowingContinuation { readContinuation = $0 }
    }

    func write(_ data: Data) async throws {
        writeRequested = true
        let waiters = writeWaiters
        writeWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        await withCheckedContinuation { writeContinuation = $0 }
        try Task.checkCancellation()
    }

    func close() -> Bool {
        closed = true
        readContinuation?.resume(returning: Data())
        readContinuation = nil
        writeContinuation?.resume()
        writeContinuation = nil
        return true
    }

    func waitUntilWriteRequested() async throws {
        if writeRequested { return }
        await withCheckedContinuation { writeWaiters.append($0) }
    }

    func releaseWrite() {
        writeContinuation?.resume()
        writeContinuation = nil
    }
}

private actor TestScrcpyProcess: AndroidScrcpyProcessLeasing {
    private let report: AndroidScrcpyCleanupReport
    private var recoveryReports: [AndroidScrcpyCleanupReport]
    private var waiter: CheckedContinuation<AndroidCommandResult, any Error>?
    private(set) var stopCount = 0
    private(set) var recoverCount = 0

    init(report: AndroidScrcpyCleanupReport = .init(
        processTerminated: true,
        guestProcessAbsent: true,
        issues: []
    ), recoveryReports: [AndroidScrcpyCleanupReport] = []) {
        self.report = report
        self.recoveryReports = recoveryReports
    }

    func waitForExit() async throws -> AndroidCommandResult {
        try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func stop() -> AndroidScrcpyCleanupReport {
        stopCount += 1
        waiter?.resume(throwing: CancellationError())
        waiter = nil
        return report
    }

    func exit() {
        waiter?.resume(returning: AndroidCommandResult(
            termination: .exited(1),
            standardOutput: "",
            standardError: ""
        ))
        waiter = nil
    }

    func recoverAbsence(guestSerial _: String?) -> AndroidScrcpyCleanupReport {
        recoverCount += 1
        return recoveryReports.isEmpty ? report : recoveryReports.removeFirst()
    }
}

private enum TestScrcpyError: Error {
    case noSocket
    case socketFailure(Int32)
}

private func eventually(
    timeout: Duration = .seconds(2),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        guard clock.now < deadline else { throw TestScrcpyError.noSocket }
        try await clock.sleep(for: .milliseconds(5))
    }
}

private extension Array {
    var single: Element? { count == 1 ? self[0] : nil }
}

// MARK: Foldable: the lit panel follows every epoch

extension AndroidScrcpyScreenStreamSourceTests {
    @Test("A device without a live resolver publishes no display")
    func singleDisplayHasNoDisplay() async throws {
        let video = TestScrcpySocket(reads: [Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400) + Self.idr(1)])
        let listener = TestScrcpyListener(sockets: [video, TestScrcpySocket()])
        let callbacks = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: TestScrcpyProcess())
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        try await eventually { callbacks.packets.count == 1 }
        #expect(callbacks.packets[0].geometry.display == nil)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    @Test("A live geometry the packet contradicts is read again, then the opened geometry stands")
    func contradictingLiveGeometryFallsBack() async throws {
        let reads = TestIntegerProbe()
        let live: AndroidScrcpyLiveGeometryResolver = {
            _ = reads.increment()
            return try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 692, height: 717),
                pixelSize: ScreenPixelSize(width: 2_076, height: 2_152),
                scale: 3
            )
        }
        let video = TestScrcpySocket(reads: [Self.metadata(name: "Pixel") + Self.session(width: 1_080, height: 2_400) + Self.idr(1)])
        let listener = TestScrcpyListener(sockets: [video, TestScrcpySocket()])
        let callbacks = TestScrcpyCallbacks()
        let source = Self.source(listener: listener, process: TestScrcpyProcess(), liveGeometryResolver: live)
        try source.start(
            declaredGeometry: Self.declaredGeometry(),
            onEvent: { callbacks.emit($0) },
            onTerminal: { callbacks.terminate($0) }
        )
        try await eventually { callbacks.packets.count == 1 }
        #expect(reads.value == 2)
        #expect(callbacks.packets[0].geometry.display == nil)
        #expect(callbacks.packets[0].geometry.pixelSize == (try ScreenPixelSize(width: 1_080, height: 2_400)))
        #expect(callbacks.terminal == nil)
        #expect((await source.stop()).resourceAbsenceProven)
    }

    private static func idr(_ timestamp: UInt64) -> Data {
        packet(flag: 0x20, timestamp: timestamp, payload: Data([0, 0, 0, 1, 0x65, 0x80]))
    }
}


private extension TestScrcpyCallbacks {
    var packets: [AndroidScreenStreamPacket] {
        events.compactMap { event in
            if case let .packet(packet) = event { return packet }
            return nil
        }
    }
}

/// The adb server's smart socket as the scrcpy tunnel uses it: `host:transport:<serial>` answers
/// OKAY; `localabstract:<socket>` answers FAIL for the first `refusals` opens (the device server is
/// not listening yet), then OKAY. The first device socket gets scrcpy's forward-mode byte and the
/// video bytes; the second is the control socket, whose reads the test inspects.
private final class FakeADBServer: Sendable {
    private struct State {
        var services: [String] = []
        var refusals: Int
        var deviceSockets = 0
        var control: Int32 = -1
        var open: [Int32] = []
        var stopped = false
    }

    let port: UInt16
    private let listener: Int32
    private let videoBytes: Data
    private let state: Mutex<State>

    init(videoBytes: Data, refusals: Int) throws {
        self.videoBytes = videoBytes
        state = Mutex(State(refusals: refusals))
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw TestScrcpyError.socketFailure(errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(descriptor, 8) == 0 else {
            Darwin.close(descriptor)
            throw TestScrcpyError.socketFailure(errno)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(descriptor, $0, &length)
            }
        }
        listener = descriptor
        port = UInt16(bigEndian: actual.sin_port)
        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    var services: [String] { state.withLock { $0.services } }

    func consumeResetVideo() -> Bool {
        let descriptor = state.withLock { $0.stopped ? -1 : $0.control }
        guard descriptor >= 0 else { return false }
        var byte: UInt8 = 0
        return Darwin.recv(descriptor, &byte, 1, MSG_DONTWAIT) == 1
            && byte == AndroidScrcpyProtocol.resetVideoControlMessage.first
    }

    func stop() {
        let descriptors = state.withLock { state -> [Int32] in
            guard !state.stopped else { return [] }
            state.stopped = true
            return state.open
        }
        for descriptor in descriptors {
            _ = Darwin.shutdown(descriptor, SHUT_RDWR)
            Darwin.close(descriptor)
        }
        _ = Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
    }

    private func acceptLoop() {
        while true {
            let connection = Darwin.accept(listener, nil, nil)
            guard connection >= 0 else { return }
            let keep = state.withLock { state -> Bool in
                guard !state.stopped else { return false }
                state.open.append(connection)
                return true
            }
            guard keep else { Darwin.close(connection); return }
            serve(connection)
        }
    }

    private func serve(_ connection: Int32) {
        guard let transport = readRequest(connection) else { return }
        record(transport)
        write(Data("OKAY".utf8), to: connection)
        guard let socket = readRequest(connection) else { return }
        record(socket)
        let index = state.withLock { state -> Int? in
            guard state.refusals == 0 else {
                state.refusals -= 1
                return nil
            }
            defer { state.deviceSockets += 1 }
            if state.deviceSockets == 1 { state.control = connection }
            return state.deviceSockets
        }
        guard let index else {
            let reason = Data("closed".utf8)
            write(Data("FAIL".utf8) + Data(String(format: "%04x", reason.count).utf8) + reason, to: connection)
            _ = Darwin.shutdown(connection, SHUT_RDWR)
            return
        }
        write(Data("OKAY".utf8), to: connection)
        if index == 0 { write(Data([0]) + videoBytes, to: connection) }
    }

    private func record(_ service: String) {
        state.withLock { $0.services.append(service) }
    }

    private func readRequest(_ connection: Int32) -> String? {
        guard let header = read(4, from: connection),
              let length = Int(String(decoding: header, as: UTF8.self), radix: 16),
              let body = read(length, from: connection)
        else { return nil }
        return String(decoding: body, as: UTF8.self)
    }

    private func read(_ count: Int, from connection: Int32) -> Data? {
        var data = Data()
        var byte = [UInt8](repeating: 0, count: max(count, 1))
        while data.count < count {
            let received = Darwin.recv(connection, &byte, count - data.count, 0)
            guard received > 0 else { return nil }
            data.append(contentsOf: byte[0 ..< received])
        }
        return data
    }

    private func write(_ data: Data, to connection: Int32) {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.send(connection, base.advanced(by: offset), bytes.count - offset, 0)
                guard written > 0 else { return }
                offset += written
            }
        }
    }
}
