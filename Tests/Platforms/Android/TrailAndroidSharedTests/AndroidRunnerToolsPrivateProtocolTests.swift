import Foundation
import Testing
import TrailRuntime

@testable import TrailAndroidShared

@Suite("Android Runner Tools private protocol")
struct AndroidRunnerToolsPrivateProtocolTests {
    private static let requestID = "tools-request-1"
    private static let runnerInstanceID = "runner-instance-1"

    @Test("Accessibility requests carry the fixed bounded contract")
    func accessibilityRequestSchema() throws {
        let tree = try AndroidRunnerPrivateProtocol.accessibilityTreeBody(
            requestID: Self.requestID,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        let treeEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerAccessibilityTreeRequestPayload>.self,
            from: tree,
        )
        #expect(treeEnvelope.type == AndroidRunnerMessageType.accessibilityTree)
        #expect(treeEnvelope.payload.maximumNodeCount == 3000)
        #expect(treeEnvelope.payload.maximumDepth == 60)

        let point = try NormalizedPoint(x: 0.25, y: 0.75)
        let hitTest = try AndroidRunnerPrivateProtocol.accessibilityHitTestBody(
            requestID: Self.requestID,
            point: point,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        let hitTestEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerAccessibilityHitTestRequestPayload>.self,
            from: hitTest,
        )
        #expect(hitTestEnvelope.type == AndroidRunnerMessageType.accessibilityHitTest)
        #expect(hitTestEnvelope.payload.x == point.x)
        #expect(hitTestEnvelope.payload.y == point.y)

        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeBody(
                requestID: Self.requestID,
                maximumNodeCount: 2999,
                maximumDepth: 60,
            )
        }
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeBody(
                requestID: Self.requestID,
                maximumNodeCount: 3000,
                maximumDepth: 59,
            )
        }
    }

    @Test("Accessibility tree and hit-test decode bounded nominal DTOs")
    func accessibilityResponses() throws {
        let nodes = [
            Self.node(index: 0, parentIndex: nil, depth: 0, role: "window"),
            Self.node(
                index: 1,
                parentIndex: 0,
                depth: 1,
                role: "secure-text-field",
                label: "PIN",
                secure: true,
            ),
        ]
        let treeBody = try Self.treeResponse(nodes: nodes)
        let tree = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
            from: treeBody,
            requestID: Self.requestID,
            runnerInstanceID: Self.runnerInstanceID,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        #expect(tree.nodes.map(\.index) == [0, 1])
        #expect(tree.nodes[1].parentIndex == 0)
        #expect(tree.nodes[1].secure)
        #expect(tree.nodes[1].value == nil)
        #expect(try tree.geometry.pixelSize == ScreenPixelSize(width: 200, height: 400))

        let hitBody = try Self.hitTestResponse(node: nodes[1])
        let hit = try AndroidRunnerPrivateProtocol.accessibilityHitTestResult(
            from: hitBody,
            requestID: Self.requestID,
            runnerInstanceID: Self.runnerInstanceID,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        #expect(hit.node?.index == 1)
        #expect(hit.node?.label == "PIN")
    }

    @Test("Accessibility nodes carry heading and check state; absent means not observed")
    func accessibilitySemanticFlags() throws {
        var title = Self.node(index: 1, parentIndex: 0, depth: 1, role: "StaticText", label: "Settings")
        title.heading = true
        title.checkable = false
        var toggle = Self.node(index: 2, parentIndex: 0, depth: 1, role: "Switch", label: "Wi-Fi")
        toggle.heading = false
        toggle.checkable = true
        toggle.checked = false
        let nodes = [Self.node(index: 0, parentIndex: nil, depth: 0, role: "window"), title, toggle]
        let tree = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
            from: try Self.treeResponse(nodes: nodes),
            requestID: Self.requestID,
            runnerInstanceID: Self.runnerInstanceID,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        #expect(tree.nodes[0].heading == nil)
        #expect(tree.nodes[0].checkable == nil)
        #expect(tree.nodes[1].heading == true)
        #expect(tree.nodes[2].checkable == true)
        #expect(tree.nodes[2].checked == false)

        var orphan = Self.node(index: 0, parentIndex: nil, depth: 0)
        orphan.checked = true
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: try Self.treeResponse(nodes: [orphan]),
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }
    }

    @Test("Accessibility tree carries class, package, active app and truncation")
    func accessibilityOwnerAndTruncation() throws {
        var root = Self.node(index: 0, parentIndex: nil, depth: 0, role: "window")
        root.className = "android.widget.FrameLayout"
        root.packageName = "com.trail.sample"
        let tree = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
            from: try Self.treeResponse(
                nodes: [root],
                applicationID: "com.trail.sample",
                truncationReason: "node_limit"
            ),
            requestID: Self.requestID,
            runnerInstanceID: Self.runnerInstanceID,
            maximumNodeCount: 3000,
            maximumDepth: 60,
        )
        #expect(tree.nodes[0].className == "android.widget.FrameLayout")
        #expect(tree.nodes[0].packageName == "com.trail.sample")
        #expect(tree.applicationID == "com.trail.sample")
        #expect(tree.truncationReason == "node_limit")

        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: try Self.treeResponse(nodes: [root], truncationReason: "probe_limit"),
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }
    }

    @Test(
        "Accessibility rejects malformed preorder, depth, secure values and text bounds",
        arguments: AccessibilityMalformedCase.allCases,
    )
    func rejectsMalformedAccessibility(_ malformedCase: AccessibilityMalformedCase) throws {
        let nodes: [AndroidRunnerAccessibilityNodePayload] = switch malformedCase {
        case .index:
            [Self.node(index: 1, parentIndex: nil, depth: 0)]
        case .parent:
            [
                Self.node(index: 0, parentIndex: nil, depth: 0),
                Self.node(index: 1, parentIndex: nil, depth: 1),
            ]
        case .depth:
            [Self.node(index: 0, parentIndex: nil, depth: 61)]
        case .secureValue:
            [
                Self.node(
                    index: 0,
                    parentIndex: nil,
                    depth: 0,
                    value: "secret",
                    secure: true,
                ),
            ]
        case .text:
            [
                Self.node(
                    index: 0,
                    parentIndex: nil,
                    depth: 0,
                    label: String(repeating: "x", count: 16385),
                ),
            ]
        case .aggregateText:
            (0 ..< 129).map { index in
                Self.node(
                    index: index,
                    parentIndex: nil,
                    depth: 0,
                    label: String(repeating: "x", count: 16384),
                )
            }
        }

        let body = try Self.treeResponse(nodes: nodes)
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: body,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }
    }

    @Test("Accessibility rejects response correlation and geometry mismatches")
    func rejectsAccessibilityMismatches() throws {
        let nodes = [Self.node(index: 0, parentIndex: nil, depth: 0)]
        let body = try Self.treeResponse(nodes: nodes, requestID: "other-request")
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: body,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }

        let invalidGeometry = AndroidRunnerScreenGeometryPayload(
            viewportInScreenPoints: AndroidRunnerScreenRectPayload(
                x: 0,
                y: 0,
                width: -1,
                height: 200,
            ),
            pixelSize: nil,
            scale: 1,
            orientation: ScreenOrientation.portrait.rawValue,
            devicePhysicalOrientation: nil,
        )
        let invalidBody = try Self.treeResponse(nodes: nodes, geometry: invalidGeometry)
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.accessibilityTreeSnapshot(
                from: invalidBody,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                maximumNodeCount: 3000,
                maximumDepth: 60,
            )
        }
    }

    @Test("Regional locales round-trip bodies and strictly validated results")
    func regionalLocalesRoundTrip() throws {
        let readBody = try AndroidRunnerPrivateProtocol.regionalLocalesReadBody(
            requestID: Self.requestID,
        )
        let readEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerEmptyPayload>.self,
            from: readBody,
        )
        #expect(readEnvelope.type == AndroidRunnerMessageType.regionalLocalesRead)

        let languages = ["pt-BR", "en-US"]
        let writeBody = try AndroidRunnerPrivateProtocol.regionalLocalesWriteBody(
            requestID: Self.requestID,
            languages: languages,
        )
        let writeEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerRegionalLocalesPayload>.self,
            from: writeBody,
        )
        #expect(writeEnvelope.type == AndroidRunnerMessageType.regionalLocalesWrite)
        #expect(writeEnvelope.payload.languages == languages)

        for invalid in [[], ["pt BR"], Array(repeating: "en", count: 17)] {
            #expect(throws: TrailError.self) {
                _ = try AndroidRunnerPrivateProtocol.regionalLocalesWriteBody(
                    requestID: Self.requestID,
                    languages: invalid,
                )
            }
        }

        let result = try Self.regionalLocalesResponse(
            type: AndroidRunnerMessageType.regionalLocalesReadResult,
            languages: languages,
        )
        #expect(
            try AndroidRunnerPrivateProtocol.regionalLocales(
                from: result,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.regionalLocalesReadResult,
            ) == languages,
        )
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.regionalLocales(
                from: result,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.regionalLocalesWriteResult,
            )
        }
    }

    private static func regionalLocalesResponse(type: String, languages: [String]) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: type,
                requestID: requestID,
                payload: AndroidRunnerRegionalLocalesResultPayload(
                    runnerInstanceID: runnerInstanceID,
                    languages: languages,
                ),
            ),
        )
    }

    @Test("Supported regional lists round-trip and are validated strictly")
    func regionalSupportedRoundTrip() throws {
        let body = try AndroidRunnerPrivateProtocol.regionalSupportedReadBody(requestID: Self.requestID)
        let envelope = try JSONDecoder().decode(AndroidRunnerEnvelope<AndroidRunnerEmptyPayload>.self, from: body)
        #expect(envelope.type == AndroidRunnerMessageType.regionalSupportedRead)

        func response(languages: [String], timeZones: [String], type: String? = nil) throws -> Data {
            try AndroidRunnerPrivateProtocol.encode(
                AndroidRunnerEnvelope(
                    version: AndroidRunnerPrivateProtocol.version,
                    type: type ?? AndroidRunnerMessageType.regionalSupportedReadResult,
                    requestID: Self.requestID,
                    payload: AndroidRunnerRegionalSupportedResultPayload(
                        runnerInstanceID: Self.runnerInstanceID,
                        languages: languages,
                        timeZones: timeZones,
                    ),
                ),
            )
        }
        func parse(_ data: Data) throws -> AndroidRunnerRegionalSupported {
            try AndroidRunnerPrivateProtocol.regionalSupported(
                from: data,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
            )
        }

        let supported = try parse(response(languages: ["pt-BR", "en-US"], timeZones: ["America/Sao_Paulo"]))
        #expect(supported.languages == ["pt-BR", "en-US"])
        #expect(supported.timeZones == ["America/Sao_Paulo"])
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try parse(response(languages: ["pt BR"], timeZones: []))
        }
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try parse(response(languages: [], timeZones: [""]))
        }
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try parse(
                response(languages: [], timeZones: [], type: AndroidRunnerMessageType.regionalLocalesReadResult)
            )
        }
    }

    @Test("Fused mock location bodies and strictly validated results")
    func fusedMockLocationRoundTrip() throws {
        let setBody = try AndroidRunnerPrivateProtocol.locationFusedMockSetBody(
            requestID: Self.requestID,
            latitude: -23.55,
            longitude: -46.63,
        )
        let setEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerFusedMockSetPayload>.self,
            from: setBody,
        )
        #expect(setEnvelope.type == AndroidRunnerMessageType.locationFusedMockSet)
        #expect(setEnvelope.payload == AndroidRunnerFusedMockSetPayload(latitude: -23.55, longitude: -46.63))
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.locationFusedMockSetBody(
                requestID: Self.requestID,
                latitude: 91,
                longitude: 0,
            )
        }
        let clearEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerEmptyPayload>.self,
            from: try AndroidRunnerPrivateProtocol.locationFusedMockClearBody(requestID: Self.requestID),
        )
        #expect(clearEnvelope.type == AndroidRunnerMessageType.locationFusedMockClear)

        let active = try Self.fusedMockResponse(active: true, reason: nil)
        #expect(
            try AndroidRunnerPrivateProtocol.fusedMockResult(
                from: active,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.locationFusedMockSetResult,
            ) == AndroidRunnerFusedMockResult(active: true),
        )
        let refused = try Self.fusedMockResponse(active: false, reason: "play_services_unavailable")
        #expect(
            try AndroidRunnerPrivateProtocol.fusedMockResult(
                from: refused,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.locationFusedMockSetResult,
            ) == AndroidRunnerFusedMockResult(active: false, reason: "play_services_unavailable"),
        )
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.fusedMockResult(
                from: try Self.fusedMockResponse(active: false, reason: "made_up"),
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.locationFusedMockSetResult,
            )
        }
    }

    private static func fusedMockResponse(active: Bool, reason: String?) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.locationFusedMockSetResult,
                requestID: requestID,
                payload: AndroidRunnerFusedMockResultPayload(
                    runnerInstanceID: runnerInstanceID,
                    active: active,
                    reason: reason,
                ),
            ),
        )
    }

    @Test("Microphone requests carry strict payloads and refuse what the Runner would")
    func microphoneRequests() throws {
        let set = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerMicrophoneSetPayload>.self,
            from: try AndroidRunnerPrivateProtocol.microphoneSetBody(
                requestID: Self.requestID, packageName: "com.example.app", audioBytes: 96_000, loop: true,
            ),
        )
        #expect(set.type == AndroidRunnerMessageType.microphoneSet)
        #expect(set.payload == AndroidRunnerMicrophoneSetPayload(
            packageName: "com.example.app", audioBytes: 96_000, loop: true, live: false
        ))
        let live = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerMicrophoneSetPayload>.self,
            from: try AndroidRunnerPrivateProtocol.microphoneSetBody(
                requestID: Self.requestID, packageName: "com.example.app", audioBytes: 0, loop: false, live: true,
            ),
        )
        #expect(live.payload == AndroidRunnerMicrophoneSetPayload(
            packageName: "com.example.app", audioBytes: 0, loop: false, live: true
        ))
        for (audioBytes, loop) in [(2, false), (0, true)] {
            #expect(throws: AndroidRunnerPrivateProtocolError.self) {
                _ = try AndroidRunnerPrivateProtocol.microphoneSetBody(
                    requestID: Self.requestID, packageName: "com.example.app", audioBytes: audioBytes, loop: loop, live: true,
                )
            }
        }
        for (packageName, audioBytes) in [
            ("com.example.app", 3), ("com.example.app", -2),
            ("com.example.app", AndroidRunnerPrivateProtocol.maximumMicrophoneAudioBytes + 2),
            ("example", 0), ("com..example", 0), ("com.1example", 0), ("com.example'; reboot", 0),
        ] {
            #expect(throws: AndroidRunnerPrivateProtocolError.self) {
                _ = try AndroidRunnerPrivateProtocol.microphoneSetBody(
                    requestID: Self.requestID, packageName: packageName, audioBytes: audioBytes, loop: false,
                )
            }
        }

        let chunk = Data((0 ..< 600).map { UInt8($0 % 251) })
        let audioBody = try AndroidRunnerPrivateProtocol.microphoneAudioBody(
            requestID: Self.requestID, offset: 4, chunk: chunk,
        )
        let audio = try JSONDecoder().decode(AndroidRunnerEnvelope<AndroidRunnerMicrophoneAudioPayload>.self, from: audioBody)
        #expect(audio.type == AndroidRunnerMessageType.microphoneAudio)
        #expect(audio.payload == AndroidRunnerMicrophoneAudioPayload(offset: 4, audioBase64: chunk.base64EncodedString()))
        #expect(!audioBody.contains(UInt8(ascii: "\n")))
        let largest = try AndroidRunnerPrivateProtocol.microphoneAudioBody(
            requestID: Self.requestID, offset: 0,
            chunk: Data(count: AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes),
        )
        #expect(largest.count <= AndroidRunnerPrivateProtocol.maximumControlFrameSize)
        for (offset, count) in [(0, 0), (0, 3), (1, 2), (-2, 2), (0, AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes + 2)] {
            #expect(throws: AndroidRunnerPrivateProtocolError.self) {
                _ = try AndroidRunnerPrivateProtocol.microphoneAudioBody(
                    requestID: Self.requestID, offset: offset, chunk: Data(count: count),
                )
            }
        }

        let streamBody = try AndroidRunnerPrivateProtocol.microphoneStreamBody(requestID: Self.requestID, chunk: chunk)
        let stream = try JSONDecoder().decode(AndroidRunnerEnvelope<AndroidRunnerMicrophoneStreamPayload>.self, from: streamBody)
        #expect(stream.type == AndroidRunnerMessageType.microphoneStream)
        #expect(stream.payload == AndroidRunnerMicrophoneStreamPayload(audioBase64: chunk.base64EncodedString()))
        #expect(!streamBody.contains(UInt8(ascii: "\n")))
        for count in [0, 3, AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes + 2] {
            #expect(throws: AndroidRunnerPrivateProtocolError.self) {
                _ = try AndroidRunnerPrivateProtocol.microphoneStreamBody(requestID: Self.requestID, chunk: Data(count: count))
            }
        }

        for (body, type) in [
            (try AndroidRunnerPrivateProtocol.microphoneClearBody(requestID: Self.requestID), AndroidRunnerMessageType.microphoneClear),
            (try AndroidRunnerPrivateProtocol.microphoneStateBody(requestID: Self.requestID), AndroidRunnerMessageType.microphoneState),
            (
                try AndroidRunnerPrivateProtocol.subscribeBody(.microphoneChanged, requestID: Self.requestID),
                "runner.microphone.subscribe"
            ),
        ] {
            #expect(try JSONDecoder().decode(AndroidRunnerEnvelope<AndroidRunnerEmptyPayload>.self, from: body).type == type)
        }
    }

    @Test("Microphone results are validated strictly")
    func microphoneResults() throws {
        func result(_ payload: AndroidRunnerMicrophoneResultPayload, type: String = AndroidRunnerMessageType.microphoneSetResult) throws -> AndroidRunnerMicrophoneResult {
            try AndroidRunnerPrivateProtocol.microphoneResult(
                from: try Self.response(type: type, payload: payload),
                requestID: Self.requestID, runnerInstanceID: Self.runnerInstanceID,
                expectedType: AndroidRunnerMessageType.microphoneSetResult,
            )
        }
        #expect(try result(.init(runnerInstanceID: Self.runnerInstanceID, active: true, reason: nil)) == .init(active: true))
        #expect(
            try result(.init(runnerInstanceID: Self.runnerInstanceID, active: false, reason: "routing_refused"))
                == .init(active: false, reason: "routing_refused"),
        )
        for payload in [
            AndroidRunnerMicrophoneResultPayload(runnerInstanceID: Self.runnerInstanceID, active: false, reason: "made_up"),
            AndroidRunnerMicrophoneResultPayload(runnerInstanceID: Self.runnerInstanceID, active: true, reason: "app_not_found"),
            AndroidRunnerMicrophoneResultPayload(runnerInstanceID: "another-runner", active: true, reason: nil),
        ] {
            #expect(throws: AndroidRunnerPrivateProtocolError.self) { _ = try result(payload) }
        }
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try result(
                .init(runnerInstanceID: Self.runnerInstanceID, active: false, reason: nil),
                type: AndroidRunnerMessageType.microphoneClearResult,
            )
        }

        #expect(
            try AndroidRunnerPrivateProtocol.microphoneAudioAccepted(
                from: try Self.response(
                    type: AndroidRunnerMessageType.microphoneAudioResult,
                    payload: AndroidRunnerMicrophoneAudioResultPayload(runnerInstanceID: Self.runnerInstanceID, accepted: false),
                ),
                requestID: Self.requestID, runnerInstanceID: Self.runnerInstanceID,
            ) == false,
        )

        func state(_ active: Bool, _ recording: Bool, _ recordings: Int) throws -> AndroidRunnerMicrophoneState {
            try AndroidRunnerPrivateProtocol.microphoneState(
                from: try Self.response(
                    type: AndroidRunnerMessageType.microphoneStateResult,
                    payload: AndroidRunnerMicrophoneStatePayload(
                        runnerInstanceID: Self.runnerInstanceID, active: active, recording: recording, recordings: recordings,
                    ),
                ),
                requestID: Self.requestID, runnerInstanceID: Self.runnerInstanceID,
            )
        }
        #expect(try state(true, true, 2) == AndroidRunnerMicrophoneState(active: true, recording: true, recordings: 2))
        #expect(throws: AndroidRunnerPrivateProtocolError.self) { _ = try state(true, false, -1) }
        #expect(throws: AndroidRunnerPrivateProtocolError.self) { _ = try state(false, true, 1) }

        let push = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version, type: "runner.microphone.changed", requestID: nil,
                payload: AndroidRunnerInstancePayload(runnerInstanceID: Self.runnerInstanceID),
            ),
        )
        #expect(AndroidRunnerPrivateProtocol.push(in: push) == .microphoneChanged)
    }

    private static func response(type: String, payload: some Codable & Sendable) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(version: AndroidRunnerPrivateProtocol.version, type: type, requestID: requestID, payload: payload),
        )
    }

    @Test("Clipboard round-trips canonical UTF-8 base64 and exact byte counts")
    func clipboardRoundTrip() throws {
        let text = "Olá, Android 👋"
        let writeBody = try AndroidRunnerPrivateProtocol.clipboardWriteBody(
            requestID: Self.requestID,
            text: text,
        )
        let writeEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerClipboardWritePayload>.self,
            from: writeBody,
        )
        #expect(writeEnvelope.type == AndroidRunnerMessageType.clipboardWrite)
        #expect(Data(base64Encoded: writeEnvelope.payload.textBase64) == Data(text.utf8))

        let writeResult = try Self.clipboardWriteResponse(byteCount: text.utf8.count)
        #expect(
            try AndroidRunnerPrivateProtocol.clipboardWriteByteCount(
                from: writeResult,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedByteCount: text.utf8.count,
            ) == text.utf8.count,
        )

        let readResult = try Self.clipboardReadResponse(data: Data(text.utf8))
        #expect(
            try AndroidRunnerPrivateProtocol.clipboardReadText(
                from: readResult,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
            ) == text,
        )
    }

    @Test("Clipboard support probe is side-effect free and preserves read/write asymmetry")
    func clipboardSupportProbe() throws {
        let request = try AndroidRunnerPrivateProtocol.clipboardSupportBody(
            requestID: Self.requestID,
        )
        let requestEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerEmptyPayload>.self,
            from: request,
        )
        #expect(requestEnvelope.type == AndroidRunnerMessageType.clipboardSupport)

        let response = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardSupportResult,
                requestID: Self.requestID,
                payload: AndroidRunnerClipboardSupportPayload(
                    runnerInstanceID: Self.runnerInstanceID,
                    read: true,
                    write: false,
                ),
            ),
        )
        let support = try AndroidRunnerPrivateProtocol.clipboardToolsSupport(
            from: response,
            requestID: Self.requestID,
            runnerInstanceID: Self.runnerInstanceID,
        )
        #expect(support.read)
        #expect(!support.write)
    }

    @Test("Clipboard rejects malformed UTF-8, noncanonical base64, oversized text and count drift")
    func rejectsInvalidClipboardPayloads() throws {
        let invalidUTF8 = try Self.clipboardReadResponse(data: Data([0xC3, 0x28]))
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.clipboardReadText(
                from: invalidUTF8,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
            )
        }

        let malformedBase64 = try Self.clipboardReadResponse(textBase64: "not base64")
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.clipboardReadText(
                from: malformedBase64,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
            )
        }

        let oversizedRead = try Self.clipboardReadResponse(
            data: Data(repeating: 0x41, count: 4 * 1024 * 1024 + 1),
        )
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.clipboardReadText(
                from: oversizedRead,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
            )
        }

        let tooLarge = String(repeating: "x", count: 4 * 1024 * 1024 + 1)
        #expect(throws: TrailError.self) {
            _ = try AndroidRunnerPrivateProtocol.clipboardWriteBody(
                requestID: Self.requestID,
                text: tooLarge,
            )
        }

        let result = try Self.clipboardWriteResponse(byteCount: 3)
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.clipboardWriteByteCount(
                from: result,
                requestID: Self.requestID,
                runnerInstanceID: Self.runnerInstanceID,
                expectedByteCount: 4,
            )
        }
    }

    enum AccessibilityMalformedCase: CaseIterable, Sendable {
        case index
        case parent
        case depth
        case secureValue
        case text
        case aggregateText
    }

    private static func treeResponse(
        nodes: [AndroidRunnerAccessibilityNodePayload],
        requestID: String = "tools-request-1",
        geometry: AndroidRunnerScreenGeometryPayload? = nil,
        applicationID: String? = nil,
        truncationReason: String? = nil,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.accessibilityTreeResult,
                requestID: requestID,
                payload: AndroidRunnerAccessibilityTreePayload(
                    runnerInstanceID: runnerInstanceID,
                    geometry: geometry ?? Self.geometry,
                    nodes: nodes,
                    applicationID: applicationID,
                    truncationReason: truncationReason,
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private static func hitTestResponse(
        node: AndroidRunnerAccessibilityNodePayload?,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.accessibilityHitTestResult,
                requestID: requestID,
                payload: AndroidRunnerAccessibilityHitTestPayload(
                    runnerInstanceID: runnerInstanceID,
                    geometry: geometry,
                    node: node,
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private static func clipboardReadResponse(data: Data) throws -> Data {
        try clipboardReadResponse(textBase64: data.base64EncodedString())
    }

    private static func clipboardReadResponse(textBase64: String) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardReadResult,
                requestID: requestID,
                payload: AndroidRunnerClipboardReadPayload(
                    runnerInstanceID: runnerInstanceID,
                    textBase64: textBase64,
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumToolFrameSize,
        )
    }

    private static func clipboardWriteResponse(byteCount: Int) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.clipboardWriteResult,
                requestID: requestID,
                payload: AndroidRunnerClipboardWriteResultPayload(
                    runnerInstanceID: runnerInstanceID,
                    byteCount: byteCount,
                ),
            ),
        )
    }

    private static func node(
        index: Int,
        parentIndex: Int?,
        depth: Int,
        role: String? = nil,
        label: String? = nil,
        value: String? = nil,
        secure: Bool = false,
    ) -> AndroidRunnerAccessibilityNodePayload {
        AndroidRunnerAccessibilityNodePayload(
            index: index,
            parentIndex: parentIndex,
            depth: depth,
            role: role,
            subrole: nil,
            label: label,
            identifier: nil,
            value: value,
            help: nil,
            placeholder: nil,
            roleDescription: nil,
            frameInScreenPoints: AndroidRunnerScreenRectPayload(
                x: Double(index * 10),
                y: Double(index * 20),
                width: 80,
                height: 44,
            ),
            enabled: true,
            focused: false,
            selected: false,
            traitsRaw: 0,
            secure: secure,
        )
    }

    private static let geometry = AndroidRunnerScreenGeometryPayload(
        viewportInScreenPoints: AndroidRunnerScreenRectPayload(
            x: 0,
            y: 0,
            width: 100,
            height: 200,
        ),
        pixelSize: AndroidRunnerScreenPixelSizePayload(width: 200, height: 400),
        scale: 2,
        orientation: ScreenOrientation.portrait.rawValue,
        devicePhysicalOrientation: DevicePhysicalOrientation.portrait.rawValue,
    )
}
