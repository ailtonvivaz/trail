import Foundation
import Testing
@testable import TrailAndroidShared
import TrailRuntime

@Suite("Android Runner private protocol")
struct AndroidRunnerPrivateProtocolTests {
    enum HandshakeMismatch: CaseIterable, Sendable {
        case product
        case platform
        case protocolMajor
        case protocolMinor
        case buildIdentity
        case artifactGeneration
        case daemonBootID
        case deviceID
        case bootIdentity
        case sessionID
        case generationOrdinal
        case nonce

        var expectedField: String {
            switch self {
            case .product: "product"
            case .platform: "platform"
            case .protocolMajor, .protocolMinor: "protocolVersion"
            case .buildIdentity: "buildIdentity"
            case .artifactGeneration: "artifactGeneration"
            case .daemonBootID: "daemonBootID"
            case .deviceID: "deviceID"
            case .bootIdentity: "bootIdentity"
            case .sessionID: "sessionID"
            case .generationOrdinal: "generationOrdinal"
            case .nonce: "nonce"
            }
        }
    }

    @Test("Uses the canonical Android identity and cross-language authentication vector")
    func canonicalIdentityAndAuthentication() throws {
        let fixture = try Fixture()
        let slashBearingClaims = AndroidRunnerHandshakeClaims(
            product: fixture.validClaims.product,
            platform: fixture.validClaims.platform,
            protocolVersion: fixture.validClaims.protocolVersion,
            buildIdentity: fixture.validClaims.buildIdentity,
            artifactGeneration: fixture.validClaims.artifactGeneration,
            daemonBootID: fixture.validClaims.daemonBootID,
            deviceID: fixture.validClaims.deviceID,
            bootIdentity: fixture.validClaims.bootIdentity,
            sessionID: fixture.validClaims.sessionID,
            generationOrdinal: fixture.validClaims.generationOrdinal,
            runnerInstanceID: fixture.validClaims.runnerInstanceID,
            nonce: "nonce/with/slash=",
            runnerChallenge: fixture.validClaims.runnerChallenge,
        )

        #expect(AndroidRunnerHandshakeExpectation.product == "app.vivaz.trail.runner")
        #expect(AndroidRunnerHandshakeExpectation.platform == "android-emulator")
        #expect(AndroidRunnerPrivateProtocol.version == ProtocolVersion(major: 0, minor: 2))
        #expect(
            AndroidRunnerArtifactIdentities.approved.protocolMajor
                == AndroidRunnerPrivateProtocol.version.major,
        )
        #expect(
            AndroidRunnerArtifactIdentities.approved.protocolMinor
                == AndroidRunnerPrivateProtocol.version.minor,
        )
        let canonicalAuthentication = try AndroidRunnerPrivateProtocol.authentication(
            for: fixture.validClaims,
            secret: fixture.secret,
        )
        let slashBearingAuthentication = try AndroidRunnerPrivateProtocol.authentication(
            for: slashBearingClaims,
            secret: fixture.secret,
        )
        #expect(canonicalAuthentication == "59uel/queqovo5E/c5ZKXXKXyLUKaThyLc5NFENg5A0=")
        #expect(slashBearingAuthentication == "WzDLd3cvr7VlaTCKTqTd66qSZci2QgTV9GfMJ5jjfyc=")
    }

    @Test("A screen reader batch without its monotonic sample cannot be placed on the host timeline")
    func missingJournalTime() throws {
        let body = Data("""
            {"version":{"major":0,"minor":2},"type":"runner.screen-reader.events-result","requestID":"r1",
             "payload":{"runnerInstanceID":"runner-1","entries":[],"next":0}}
            """.utf8)
        #expect(throws: AndroidRunnerPrivateProtocolError.malformedFrame) {
            try AndroidRunnerPrivateProtocol.screenReaderEvents(
                from: body, requestID: "r1", runnerInstanceID: "runner-1"
            )
        }
    }

    @Test("Accepts an exactly matching authenticated handshake")
    func acceptsExactHandshake() throws {
        let fixture = try Fixture()
        let body = try fixture.handshakeBody(claims: fixture.validClaims)

        let validated = try AndroidRunnerPrivateProtocol.validateHandshake(
            body: body,
            expectation: fixture.expectation,
            secret: fixture.secret,
        )

        #expect(validated.runnerInstanceID == "runner-1")
        #expect(validated.generationToken == fixture.expectation.generationToken)
    }

    @Test("The accepted proof is a fixed cross-language vector bound to challenge, instance and nonce (S-1)")
    func acceptedProofVector() throws {
        let fixture = try Fixture()
        let proof = try AndroidRunnerPrivateProtocol.acceptedProof(
            runnerChallenge: Fixture.runnerChallenge,
            runnerInstanceID: "runner-1",
            nonce: "nonce-1",
            secret: fixture.secret,
        )
        // HMAC-SHA256(secret, domain || 0x00 || challenge || 0x00 || runnerInstanceID || 0x00 || nonce).
        #expect(proof == "Zk8IP2WF5OmD6TN686XOFzpsvxwV4MUAXvyfX8UWT08=")
        #expect(try AndroidRunnerPrivateProtocol.acceptedProof(
            runnerChallenge: "other-challenge-bytes-0123456789",
            runnerInstanceID: "runner-1",
            nonce: "nonce-1",
            secret: fixture.secret,
        ) != proof)

        let validated = try AndroidRunnerPrivateProtocol.validateHandshake(
            body: fixture.handshakeBody(claims: fixture.validClaims),
            expectation: fixture.expectation,
            secret: fixture.secret,
        )
        let body = try AndroidRunnerPrivateProtocol.acceptedBody(
            handshake: validated,
            expectation: fixture.expectation,
            secret: fixture.secret,
        )
        let envelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerAcceptedPayload>.self,
            from: body,
        )
        #expect(envelope.type == AndroidRunnerMessageType.accepted)
        #expect(envelope.requestID == nil)
        #expect(envelope.payload.proof == proof)
    }

    @Test("A Runner challenge shorter than 16 bytes is refused")
    func refusesShortChallenge() throws {
        let fixture = try Fixture()
        let valid = fixture.validClaims
        let short = AndroidRunnerHandshakeClaims(
            product: valid.product,
            platform: valid.platform,
            protocolVersion: valid.protocolVersion,
            buildIdentity: valid.buildIdentity,
            artifactGeneration: valid.artifactGeneration,
            daemonBootID: valid.daemonBootID,
            deviceID: valid.deviceID,
            bootIdentity: valid.bootIdentity,
            sessionID: valid.sessionID,
            generationOrdinal: valid.generationOrdinal,
            runnerInstanceID: valid.runnerInstanceID,
            nonce: valid.nonce,
            runnerChallenge: "c2hvcnQ=",
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.authentication(for: short, secret: fixture.secret)
        } == .malformedFrame)
    }

    @Test("A physical device's generation authenticates with the same Runner APK")
    func acceptsPhysicalDeviceHandshake() throws {
        let fixture = try Fixture(
            deviceID: DeviceID(namespace: .androidDevice, nativeIdentifier: "TESTSERIAL01")
        )
        let validated = try AndroidRunnerPrivateProtocol.validateHandshake(
            body: try fixture.handshakeBody(claims: fixture.validClaims),
            expectation: fixture.expectation,
            secret: fixture.secret,
        )
        #expect(validated.generationToken.deviceID.rawValue == "android-device:TESTSERIAL01")
    }

    @Test("A generation for a device outside Android is refused before the Runner starts")
    func refusesForeignNamespace() throws {
        #expect(throws: TrailError.self) {
            try Fixture(deviceID: DeviceID(namespace: .iOSDevice, nativeIdentifier: "00008150-000A"))
        }
    }

    @Test("Rejects every signed identity mismatch", arguments: HandshakeMismatch.allCases)
    func rejectsSignedIdentityMismatch(_ mismatch: HandshakeMismatch) throws {
        let fixture = try Fixture()
        let body = try fixture.handshakeBody(claims: fixture.claims(mismatching: mismatch))

        let error = captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: body,
                expectation: fixture.expectation,
                secret: fixture.secret,
            )
        }

        #expect(error == .fieldMismatch(field: mismatch.expectedField))
    }

    @Test("Authenticates before trusting signed identity values")
    func authenticatesBeforeIdentityComparison() throws {
        let fixture = try Fixture()
        let wrongSecret = Data(repeating: 0xEE, count: 32)
        let body = try fixture.handshakeBody(
            claims: fixture.claims(mismatching: .buildIdentity),
            authenticationSecret: wrongSecret,
        )

        let error = captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: body,
                expectation: fixture.expectation,
                secret: fixture.secret,
            )
        }
        #expect(error == .authenticationFailed)
    }

    @Test("Rejects an envelope version mismatch and handshake request ID")
    func validatesHandshakeEnvelope() throws {
        let fixture = try Fixture()

        let wrongVersion = try fixture.handshakeBody(
            claims: fixture.validClaims,
            envelopeVersion: ProtocolVersion(major: 0, minor: 3),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: wrongVersion,
                expectation: fixture.expectation,
                secret: fixture.secret,
            )
        } == .fieldMismatch(field: "envelope.version"))

        let payload = try fixture.handshakePayload(claims: fixture.validClaims)
        let correlated = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.handshake,
                requestID: "not-allowed",
                payload: payload,
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: correlated,
                expectation: fixture.expectation,
                secret: fixture.secret,
            )
        } == .requestMismatch)
    }

    @Test("Correlates ping, pong, shutdown and closing to one Runner instance")
    func lifecycleCorrelation() throws {
        let ping = try AndroidRunnerPrivateProtocol.pingBody(requestID: "ping-1")
        #expect(String(decoding: ping, as: UTF8.self).contains("runner.ping"))

        let pong = try instanceResponse(
            type: AndroidRunnerMessageType.pong,
            requestID: "ping-1",
            runnerInstanceID: "runner-1",
        )
        try AndroidRunnerPrivateProtocol.validatePong(
            body: pong,
            requestID: "ping-1",
            runnerInstanceID: "runner-1",
        )
        #expect(captureProtocolError {
            try AndroidRunnerPrivateProtocol.validatePong(
                body: pong,
                requestID: "ping-2",
                runnerInstanceID: "runner-1",
            )
        } == .requestMismatch)

        let shutdown = try AndroidRunnerPrivateProtocol.shutdownBody(requestID: "shutdown-1")
        #expect(String(decoding: shutdown, as: UTF8.self).contains("runner.shutdown"))

        let closing = try instanceResponse(
            type: AndroidRunnerMessageType.closing,
            requestID: "shutdown-1",
            runnerInstanceID: "runner-1",
        )
        try AndroidRunnerPrivateProtocol.validateClosing(
            body: closing,
            requestID: "shutdown-1",
            runnerInstanceID: "runner-1",
        )
        #expect(captureProtocolError {
            try AndroidRunnerPrivateProtocol.validateClosing(
                body: closing,
                requestID: "shutdown-1",
                runnerInstanceID: "runner-2",
            )
        } == .runnerInstanceMismatch)
    }

    @Test("Rejects invalid and unbounded correlation IDs")
    func boundsRequestIDs() {
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.pingBody(requestID: "")
        } == .requestMismatch)
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.pingBody(
                requestID: String(repeating: "x", count: 129),
            )
        } == .requestMismatch)
    }

    @Test("Rejects invalid secrets and identity values before authentication")
    func boundsHandshakeInputs() throws {
        let fixture = try Fixture()
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.authentication(
                for: fixture.validClaims,
                secret: Data(repeating: 0, count: 31),
            )
        } == .invalidSecret)

        let oversized = fixture.replacing(
            fixture.validClaims,
            buildIdentity: String(repeating: "x", count: 513),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.authentication(
                for: oversized,
                secret: fixture.secret,
            )
        } == .malformedFrame)

        let missingInstance = AndroidRunnerHandshakeClaims(
            product: fixture.validClaims.product,
            platform: fixture.validClaims.platform,
            protocolVersion: fixture.validClaims.protocolVersion,
            buildIdentity: fixture.validClaims.buildIdentity,
            artifactGeneration: fixture.validClaims.artifactGeneration,
            daemonBootID: fixture.validClaims.daemonBootID,
            deviceID: fixture.validClaims.deviceID,
            bootIdentity: fixture.validClaims.bootIdentity,
            sessionID: fixture.validClaims.sessionID,
            generationOrdinal: fixture.validClaims.generationOrdinal,
            runnerInstanceID: "",
            nonce: fixture.validClaims.nonce,
            runnerChallenge: fixture.validClaims.runnerChallenge,
        )
        let malformed = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.handshake,
                requestID: nil,
                payload: AndroidRunnerHandshakePayload(
                    claims: missingInstance,
                    authentication: String(repeating: "A", count: 44),
                ),
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.validateHandshake(
                body: malformed,
                expectation: fixture.expectation,
                secret: fixture.secret,
            )
        } == .malformedFrame)

        let zeroGeneration = AndroidRunnerHandshakeClaims(
            product: fixture.validClaims.product,
            platform: fixture.validClaims.platform,
            protocolVersion: fixture.validClaims.protocolVersion,
            buildIdentity: fixture.validClaims.buildIdentity,
            artifactGeneration: fixture.validClaims.artifactGeneration,
            daemonBootID: fixture.validClaims.daemonBootID,
            deviceID: fixture.validClaims.deviceID,
            bootIdentity: fixture.validClaims.bootIdentity,
            sessionID: fixture.validClaims.sessionID,
            generationOrdinal: 0,
            runnerInstanceID: fixture.validClaims.runnerInstanceID,
            nonce: fixture.validClaims.nonce,
            runnerChallenge: fixture.validClaims.runnerChallenge,
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.authentication(
                for: zeroGeneration,
                secret: fixture.secret,
            )
        } == .malformedFrame)
    }

    @Test("Validates the four-byte length before body allocation")
    func validatesLengthPrefixBeforeAllocation() throws {
        let body = Data(repeating: 0x41, count: 513)
        let frame = try AndroidRunnerPrivateProtocol.frame(body: body)
        #expect(frame.prefix(4) == Data([0x00, 0x00, 0x02, 0x01]))
        #expect(frame.dropFirst(4) == body)
        #expect(
            try AndroidRunnerPrivateProtocol.decodeFrameLength(Data(frame.prefix(4))) == 513,
        )

        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.decodeFrameLength(Data([0, 0, 0, 0]))
        } == .malformedFrame)
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.decodeFrameLength(Data([0, 0x10, 0, 1]))
        } == .frameTooLarge)
    }

    @Test("The display's rotation becomes the single panel's content rotation")
    func projectsSurfaceRotation() throws {
        func decoded(_ surfaceRotation: Int?, width: Int = 2400, height: Int = 1080) throws -> ScreenGeometry {
            let payload = AndroidRunnerScreenGeometryPayload(
                viewportInScreenPoints: AndroidRunnerScreenRectPayload(x: 0, y: 0, width: Double(width), height: Double(height)),
                pixelSize: AndroidRunnerScreenPixelSizePayload(width: width, height: height),
                scale: 1,
                orientation: (width > height ? ScreenOrientation.landscape : .portrait).rawValue,
                devicePhysicalOrientation: DevicePhysicalOrientation.portrait.rawValue,
                surfaceRotation: surfaceRotation,
            )
            let screen = try AndroidRunnerPrivateProtocol.encode(
                AndroidRunnerEnvelope(
                    version: AndroidRunnerPrivateProtocol.version,
                    type: AndroidRunnerMessageType.screen,
                    requestID: "screen-1",
                    payload: AndroidRunnerScreenPayload(runnerInstanceID: "runner-1", geometry: payload),
                ),
            )
            return try AndroidRunnerPrivateProtocol.screenGeometry(
                from: screen,
                requestID: "screen-1",
                runnerInstanceID: "runner-1",
            )
        }
        let native = try ScreenPixelSize(width: 1080, height: 2400)
        // Held in portrait, the interface kept landscape: ROTATION_90 and ROTATION_270.
        let left = try #require(try decoded(1).display)
        #expect(left.panelCount == 1 && left.posture == nil)
        #expect(left.nativePixelSize == native)
        #expect(left.contentRotation == 3)
        #expect(try decoded(3).display?.contentRotation == 1)
        #expect(try decoded(0, width: 1080, height: 2400).display?.contentRotation == 0)
        #expect(try decoded(2, width: 1080, height: 2400).display?.contentRotation == 2)
        // A Runner that does not report it leaves the geometry without a display.
        #expect(try decoded(nil).display == nil)
        #expect(captureProtocolError { _ = try decoded(4) } == .fieldMismatch(field: "geometry.surfaceRotation"))
    }

    @Test("The display's corner radii travel in the geometry payload")
    func projectsCornerRadii() throws {
        func decoded(_ radii: AndroidRunnerScreenCornerRadiiPayload?) throws -> ScreenGeometry {
            let payload = AndroidRunnerScreenGeometryPayload(
                viewportInScreenPoints: AndroidRunnerScreenRectPayload(x: 0, y: 0, width: 1080, height: 2400),
                pixelSize: AndroidRunnerScreenPixelSizePayload(width: 1080, height: 2400),
                scale: 1,
                orientation: ScreenOrientation.portrait.rawValue,
                devicePhysicalOrientation: nil,
                surfaceRotation: 0,
                cornerRadii: radii,
            )
            let screen = try AndroidRunnerPrivateProtocol.encode(
                AndroidRunnerEnvelope(
                    version: AndroidRunnerPrivateProtocol.version,
                    type: AndroidRunnerMessageType.screen,
                    requestID: "screen-1",
                    payload: AndroidRunnerScreenPayload(runnerInstanceID: "runner-1", geometry: payload),
                ),
            )
            return try AndroidRunnerPrivateProtocol.screenGeometry(
                from: screen,
                requestID: "screen-1",
                runnerInstanceID: "runner-1",
            )
        }
        let radii = try decoded(AndroidRunnerScreenCornerRadiiPayload(
            topLeft: 95, topRight: 96, bottomRight: 97, bottomLeft: 98
        )).cornerRadii
        #expect(radii == (try ScreenCornerRadii(topLeft: 95, topRight: 96, bottomRight: 97, bottomLeft: 98)))
        #expect(try decoded(nil).cornerRadii == nil)
        #expect(captureProtocolError {
            _ = try decoded(AndroidRunnerScreenCornerRadiiPayload(
                topLeft: -1, topRight: 0, bottomRight: 0, bottomLeft: 0
            ))
        } == .fieldMismatch(field: "geometry.cornerRadii"))
    }

    @Test("Projects fenced screen geometry and app-scoped perception into Runtime values")
    func projectsScreenAndPerception() throws {
        let geometry = Self.geometryPayload()
        let screen = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.screen,
                requestID: "screen-1",
                payload: AndroidRunnerScreenPayload(
                    runnerInstanceID: "runner-1",
                    geometry: geometry,
                ),
            ),
        )

        let observedGeometry = try AndroidRunnerPrivateProtocol.screenGeometry(
            from: screen,
            requestID: "screen-1",
            runnerInstanceID: "runner-1",
        )
        let expectedPixelSize = try ScreenPixelSize(width: 1080, height: 2400)
        #expect(observedGeometry.pixelSize == expectedPixelSize)
        #expect(observedGeometry.orientation == .portrait)
        #expect(
            try String(decoding: AndroidRunnerPrivateProtocol.screenBody(requestID: "screen-1"), as: UTF8.self)
                .contains(AndroidRunnerMessageType.screenGet),
        )

        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let perception = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.perceptionSnapshotResult,
                requestID: "perception-1",
                payload: AndroidRunnerPerceptionSnapshotPayload(
                    runnerInstanceID: "runner-1",
                    applicationID: request.applicationID,
                    geometry: geometry,
                    nodes: [
                        Self.node(
                            index: 0,
                            parentIndex: nil,
                            role: "application",
                            platformRole: "android.app.Application",
                        ),
                        Self.node(
                            index: 1,
                            parentIndex: 0,
                            role: "button",
                            platformRole: "android.widget.Button",
                            label: "Continue",
                        ),
                    ],
                    truncated: true,
                    truncationReason: "node_limit",
                    keyboardVisible: true,
                ),
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
        )

        let observation = try AndroidRunnerPrivateProtocol.perceptionObservation(
            from: perception,
            request: request,
            requestID: "perception-1",
            runnerInstanceID: "runner-1",
        )
        #expect(observation.applicationID == request.applicationID)
        #expect(observation.geometry == observedGeometry)
        #expect(observation.nodes.map(\.role) == [.application, .button])
        #expect(observation.nodes[1].label == "Continue")
        #expect(observation.truncated)
        #expect(observation.truncationReason == "node_limit")
        // 1.11: the input method window says the keyboard is up.
        #expect(observation.keyboardVisible == true)
        #expect(
            try String(
                decoding: AndroidRunnerPrivateProtocol.perceptionBody(
                    requestID: "perception-1",
                    applicationID: request.applicationID,
                ),
                as: UTF8.self,
            ).contains(AndroidRunnerMessageType.perceptionSnapshot),
        )
    }

    @Test("Perception carries heading and check state; checked needs checkable")
    func perceptionSemanticFlags() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        func payload(_ toggle: AndroidRunnerPerceptionNodePayload) -> AndroidRunnerPerceptionSnapshotPayload {
            var title = Self.node(index: 1, parentIndex: 0, role: "text", platformRole: "android.widget.TextView", label: "Settings")
            title.heading = true
            title.checkable = false
            return AndroidRunnerPerceptionSnapshotPayload(
                runnerInstanceID: "runner-1",
                applicationID: request.applicationID,
                geometry: Self.geometryPayload(),
                nodes: [
                    Self.node(index: 0, parentIndex: nil, role: "application", platformRole: "android.app.Application"),
                    title,
                    toggle,
                ],
                truncated: false,
                truncationReason: nil,
            )
        }
        var toggle = Self.node(index: 2, parentIndex: 0, role: "switch", platformRole: "android.widget.Switch", label: "Wi-Fi")
        toggle.heading = false
        toggle.checkable = true
        toggle.checked = true
        let body = try Self.perceptionBody(payload: payload(toggle))
        #expect(String(decoding: body, as: UTF8.self).contains("\"heading\":true"))
        let observation = try AndroidRunnerPrivateProtocol.perceptionObservation(
            from: body,
            request: request,
            requestID: "perception-1",
            runnerInstanceID: "runner-1",
        )
        #expect(observation.nodes[0].heading == nil)
        #expect(observation.nodes[1].heading == true)
        #expect(observation.nodes[1].checked == nil)
        #expect(observation.nodes[2].checkable == true)
        #expect(observation.nodes[2].checked == true)

        var orphan = Self.node(index: 2, parentIndex: 0, role: "text", platformRole: "android.widget.TextView")
        orphan.checked = false
        let malformed = try Self.perceptionBody(payload: payload(orphan))
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: malformed,
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        }
    }

    @Test("Perception carries scroll semantics; canScroll needs scrollable (J3)")
    func perceptionScrollFlags() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        func payload(_ list: AndroidRunnerPerceptionNodePayload) -> AndroidRunnerPerceptionSnapshotPayload {
            AndroidRunnerPerceptionSnapshotPayload(
                runnerInstanceID: "runner-1",
                applicationID: request.applicationID,
                geometry: Self.geometryPayload(),
                nodes: [
                    Self.node(index: 0, parentIndex: nil, role: "application", platformRole: "android.app.Application"),
                    list,
                ],
                truncated: false,
                truncationReason: nil,
            )
        }
        var list = Self.node(index: 1, parentIndex: 0, role: "list", platformRole: "androidx.recyclerview.widget.RecyclerView")
        list.scrollable = true
        list.canScrollForward = false
        list.canScrollBackward = true
        let observation = try AndroidRunnerPrivateProtocol.perceptionObservation(
            from: try Self.perceptionBody(payload: payload(list)),
            request: request,
            requestID: "perception-1",
            runnerInstanceID: "runner-1",
        )
        #expect(observation.nodes[0].scrollable == nil)
        #expect(observation.nodes[1].scrollable == true)
        #expect(observation.nodes[1].canScrollForward == false)
        #expect(observation.nodes[1].canScrollBackward == true)

        var stray = Self.node(index: 1, parentIndex: 0, role: "text", platformRole: "android.widget.TextView")
        stray.canScrollForward = true
        #expect(throws: AndroidRunnerPrivateProtocolError.self) {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: try Self.perceptionBody(payload: payload(stray)),
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        }
    }

    @Test("Rejects mismatched, malformed and unbounded perception responses")
    func rejectsInvalidPerceptionResponses() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let base = AndroidRunnerPerceptionSnapshotPayload(
            runnerInstanceID: "runner-1",
            applicationID: request.applicationID,
            geometry: Self.geometryPayload(),
            nodes: [
                Self.node(
                    index: 0,
                    parentIndex: nil,
                    role: "application",
                    platformRole: "android.app.Application",
                ),
            ],
            truncated: false,
            truncationReason: nil,
        )

        let wrongApplication = try Self.perceptionBody(
            payload: AndroidRunnerPerceptionSnapshotPayload(
                runnerInstanceID: base.runnerInstanceID,
                applicationID: "other.app",
                geometry: base.geometry,
                nodes: base.nodes,
                truncated: base.truncated,
                truncationReason: base.truncationReason,
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: wrongApplication,
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        } == .fieldMismatch(field: "perception"))

        let invalidRole = try Self.perceptionBody(
            payload: AndroidRunnerPerceptionSnapshotPayload(
                runnerInstanceID: base.runnerInstanceID,
                applicationID: base.applicationID,
                geometry: base.geometry,
                nodes: [
                    Self.node(
                        index: 0,
                        parentIndex: nil,
                        role: "not-a-role",
                        platformRole: "android.app.Application",
                    ),
                ],
                truncated: false,
                truncationReason: nil,
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: invalidRole,
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        } == .fieldMismatch(field: "perception.role"))

        let incoherentTruncation = try Self.perceptionBody(
            payload: AndroidRunnerPerceptionSnapshotPayload(
                runnerInstanceID: base.runnerInstanceID,
                applicationID: base.applicationID,
                geometry: base.geometry,
                nodes: base.nodes,
                truncated: false,
                truncationReason: "node_limit",
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: incoherentTruncation,
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        } == .fieldMismatch(field: "perception.truncationReason"))
    }

    @Test("Bounds aggregate perception text below, at and above two MiB")
    func boundsAggregatePerceptionText() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")

        for delta in [-1, 0] {
            let observation = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: Self.perceptionBody(
                    payload: Self.aggregateTextPayload(delta: delta),
                ),
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
            #expect(observation.nodes.count == 128)
            #expect(observation.truncated)
        }

        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.perceptionObservation(
                from: Self.perceptionBody(
                    payload: Self.aggregateTextPayload(delta: 1),
                ),
                request: request,
                requestID: "perception-1",
                runnerInstanceID: "runner-1",
            )
        } == .fieldMismatch(field: "perception.aggregateTextBytes"))
    }

    @Test("The Runner's overlay error code is system_overlay_present; the retired alert code is untrusted")
    func mapsOverlayErrorCode() throws {
        func decode(_ code: String) throws -> Data {
            try AndroidRunnerPrivateProtocol.encode(
                AndroidRunnerEnvelope(
                    version: AndroidRunnerPrivateProtocol.version,
                    type: AndroidRunnerMessageType.error,
                    requestID: "screen-1",
                    payload: AndroidRunnerErrorPayload(
                        runnerInstanceID: "runner-1",
                        code: code,
                        message: "A system overlay covers the app."
                    )
                )
            )
        }
        do {
            _ = try AndroidRunnerPrivateProtocol.screenGeometry(
                from: try decode("system_overlay_present"),
                requestID: "screen-1",
                runnerInstanceID: "runner-1"
            )
            Issue.record("Expected runner.error to surface as TrailError")
        } catch let error as TrailError {
            #expect(error.code == .systemOverlayPresent)
            #expect(!error.retryable)
        }
        let retired = try decode("system_alert_present")
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.screenGeometry(
                from: retired,
                requestID: "screen-1",
                runnerInstanceID: "runner-1"
            )
        } != nil)
    }

    @Test("A capture the Runner marks retryable is a transient read, not a failed wait")
    func retryableCaptureFailureIsTransient() throws {
        // A screen reader turning off while a tap's settle read walked the tree: the Runner reports
        // capability_unavailable for that capture. Unmarked, the wait stopped and the tap failed.
        func decode(retryable: Bool?) throws -> Data {
            try AndroidRunnerPrivateProtocol.encode(
                AndroidRunnerEnvelope(
                    version: AndroidRunnerPrivateProtocol.version,
                    type: AndroidRunnerMessageType.error,
                    requestID: "perception-1",
                    payload: AndroidRunnerErrorPayload(
                        runnerInstanceID: "runner-1",
                        code: "capability_unavailable",
                        message: "Android accessibility capture could not read the current window tree.",
                        retryable: retryable
                    )
                )
            )
        }
        func error(retryable: Bool?) throws -> TrailError? {
            do {
                _ = try AndroidRunnerPrivateProtocol.screenGeometry(
                    from: try decode(retryable: retryable),
                    requestID: "perception-1",
                    runnerInstanceID: "runner-1"
                )
                return nil
            } catch let error as TrailError {
                return error
            }
        }

        let interrupted = try #require(try error(retryable: true))
        #expect(interrupted.code == .capabilityUnavailable)
        #expect(interrupted.isTransientReadFailure)

        // Without the mark the code decides: a capability the Runner lacks stays final.
        let unavailable = try #require(try error(retryable: nil))
        #expect(!unavailable.retryable)
    }

    @Test("Maps bounded Runner semantic errors and rejects untrusted error codes")
    func mapsRunnerErrors() throws {
        let accepted = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: "screen-1",
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: "runner-1",
                    code: TrailErrorCode.applicationNotForeground.rawValue,
                    message: "The requested app is not foreground.",
                ),
            ),
        )
        do {
            _ = try AndroidRunnerPrivateProtocol.screenGeometry(
                from: accepted,
                requestID: "screen-1",
                runnerInstanceID: "runner-1",
            )
            Issue.record("Expected runner.error to surface as TrailError")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotForeground)
            #expect(error.retryable)
        }

        let rejected = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: "screen-1",
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: "runner-1",
                    code: TrailErrorCode.protocolMismatch.rawValue,
                    message: "Untrusted remote code.",
                ),
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.screenGeometry(
                from: rejected,
                requestID: "screen-1",
                runnerInstanceID: "runner-1",
            )
        } == .fieldMismatch(field: "runner.error.code"))
    }

    @Test("Encodes the complete strict R3 action union")
    func encodesCompleteActionUnion() throws {
        let start = try NormalizedPoint(x: 0.25, y: 0.4)
        let end = try NormalizedPoint(x: 0.75, y: 0.8)
        let short = try InputDuration(milliseconds: 100)
        let long = try InputDuration(milliseconds: 300)
        let target = try ElementTarget(
            stableID: "stable-" + String(repeating: "b", count: 64),
            accessibilityIdentifier: "input-field",
            role: .textField,
        )
        let actions: [(PlatformInputAction, InputScope, InputActionKind, Int?)] = [
            (.physical(.tap(point: start)), .physical, .tap, nil),
            (.physical(.doubleTap(point: start)), .physical, .doubleTap, nil),
            (.physical(.longPress(point: start, duration: long)), .physical, .longPress, nil),
            (.physical(.swipe(from: start, to: end, duration: short)), .physical, .swipe, nil),
            (.physical(.drag(from: start, to: end, holdDuration: short, moveDuration: long)), .physical, .drag, nil),
            (.physical(.typeFocused(text: "Olá 🌎")), .physical, .type, "Olá 🌎".utf8.count),
            (.physical(.pressKey(.return)), .physical, .pressKey, nil),
            (.physical(.home), .physical, .home, nil),
            (.physical(.back(bestEffort: false)), .physical, .back, nil),
            (.physical(.appSwitcher), .physical, .appSwitcher, nil),
            (.element(.tap(applicationID: "app.vivaz.sample", target: target)), .element, .tap, nil),
            (.element(.doubleTap(applicationID: "app.vivaz.sample", target: target)), .element, .doubleTap, nil),
            (.element(.longPress(
                applicationID: "app.vivaz.sample",
                target: target,
                duration: long,
            )), .element, .longPress, nil),
            (.element(.type(
                applicationID: "app.vivaz.sample",
                target: target,
                text: "segredo",
            )), .element, .type, "segredo".utf8.count),
        ]

        for (index, variant) in actions.enumerated() {
            let actionID = String(format: "00000000-0000-0000-0000-%012d", index + 1)
            let request = PlatformInputActionRequest(actionID: actionID, action: variant.0)
            let body = try AndroidRunnerPrivateProtocol.actionBody(
                requestID: "request-\(index)",
                request: request,
            )
            let envelope = try JSONDecoder().decode(
                AndroidRunnerEnvelope<AndroidRunnerActionRequestPayload>.self,
                from: body,
            )
            #expect(envelope.type == AndroidRunnerMessageType.actionPerform)
            #expect(envelope.payload.actionID == actionID)
            #expect(envelope.payload.scope == variant.1.rawValue)
            #expect(envelope.payload.kind == variant.2.rawValue)
            #expect(envelope.payload.text?.utf8.count == variant.3)
        }
    }

    @Test("Keeps host-fenced Shake outside the authenticated Runner action union")
    func rejectsHostFencedShake() {
        let request = PlatformInputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000100",
            action: .physical(.shake),
        )

        do {
            _ = try AndroidRunnerPrivateProtocol.actionBody(
                requestID: "request-shake",
                request: request,
            )
            Issue.record("Shake must be dispatched by the host-side Emulator sensor seam.")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        } catch {
            Issue.record("Expected a typed Trail error, got \(error)")
        }
    }

    @Test("Rejects stable-only targets before sending them to the Runner")
    func rejectsUngroundedStableTarget() throws {
        let target = try ElementTarget(stableID: "stable-" + String(repeating: "a", count: 64))
        let request = PlatformInputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000101",
            action: .element(.tap(applicationID: "app.vivaz.sample", target: target)),
        )
        do {
            _ = try AndroidRunnerPrivateProtocol.actionBody(requestID: "action-1", request: request)
            Issue.record("A stable-only target must be grounded before the Runner boundary.")
        } catch let error as TrailError {
            #expect(error.code == .invalidArgument)
        }
    }

    @Test("Validates correlated action ACK resolution and never echoes typed text")
    func validatesActionAcknowledgement() throws {
        let actionID = "00000000-0000-0000-0000-000000000102"
        let target = try ElementTarget(
            stableID: "stable-" + String(repeating: "c", count: 64),
            accessibilityIdentifier: "input-field",
            role: .textField,
        )
        let request = PlatformInputActionRequest(
            actionID: actionID,
            action: .element(.type(
                applicationID: "app.vivaz.sample",
                target: target,
                text: "secret@example.com",
            )),
        )
        let requestBody = try AndroidRunnerPrivateProtocol.actionBody(
            requestID: "request-102",
            request: request,
        )
        let requestEnvelope = try JSONDecoder().decode(
            AndroidRunnerEnvelope<AndroidRunnerActionRequestPayload>.self,
            from: requestBody,
        )
        let response = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.actionPerformed,
                requestID: "request-102",
                payload: AndroidRunnerActionPerformedPayload(
                    runnerInstanceID: "runner-1",
                    actionID: actionID,
                    scope: "element",
                    kind: "type",
                    resolution: AndroidRunnerActionResolutionPayload(
                        method: "nativeElement",
                        target: requestEnvelope.payload.target,
                        point: nil,
                        endPoint: nil,
                        frameInScreenPoints: AndroidRunnerScreenRectPayload(
                            x: 10,
                            y: 20,
                            width: 100,
                            height: 44,
                        ),
                        geometry: nil,
                    ),
                    resolutionNanoseconds: 10,
                    dispatchNanoseconds: 20,
                    // The focus tap the Runner made before typing.
                    touches: [.init(kind: "tap", points: [.init(x: 0.5, y: 0.25, ms: 0)], durationMilliseconds: 0, startMilliseconds: 3)],
                ),
            ),
        )
        let result = try AndroidRunnerPrivateProtocol.actionResult(
            from: response,
            requestID: "request-102",
            runnerInstanceID: "runner-1",
            expectedRequest: request,
        )
        #expect(result.resolution?.method == .nativeElement)
        #expect(result.resolution?.target?.stableID == nil)
        #expect(result.resolution?.target?.accessibilityIdentifier == target.accessibilityIdentifier)
        #expect(result.resolution?.target?.role == target.role)
        #expect(result.dispatchNanoseconds == 20)
        #expect(result.touches == [PerformedTouch(
            kind: .tap,
            points: [.init(x: 0.5, y: 0.25, ms: 0)],
            durationMilliseconds: 0,
            startMilliseconds: 3
        )])
        #expect(!String(decoding: response, as: UTF8.self).contains("secret@example.com"))

        let otherRequest = PlatformInputActionRequest(
            actionID: "00000000-0000-0000-0000-000000000104",
            action: request.action,
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.actionResult(
                from: response,
                requestID: "request-102",
                runnerInstanceID: "runner-1",
                expectedRequest: otherRequest,
            )
        } == .fieldMismatch(field: "action.response"))
    }

    @Test("Maps pre-mutation input errors but rejects action outcome unknown")
    func mapsBoundedInputErrors() throws {
        let actionID = "00000000-0000-0000-0000-000000000103"
        let request = PlatformInputActionRequest(
            actionID: actionID,
            action: .physical(.home),
        )
        let known = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: "request-103",
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: "runner-1",
                    code: TrailErrorCode.inputUnsupported.rawValue,
                    message: "The key is unsupported.",
                ),
            ),
        )
        do {
            _ = try AndroidRunnerPrivateProtocol.actionResult(
                from: known,
                requestID: "request-103",
                runnerInstanceID: "runner-1",
                expectedRequest: request,
            )
            Issue.record("Expected a known pre-mutation error.")
        } catch let error as TrailError {
            #expect(error.code == .inputUnsupported)
        }

        let contextChanged = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: "request-103",
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: "runner-1",
                    code: TrailErrorCode.applicationContextChanged.rawValue,
                    message: "The foreground Android package changed before mutation.",
                ),
            ),
        )
        do {
            _ = try AndroidRunnerPrivateProtocol.actionResult(
                from: contextChanged,
                requestID: "request-103",
                runnerInstanceID: "runner-1",
                expectedRequest: request,
            )
            Issue.record("Expected application context drift to remain semantic.")
        } catch let error as TrailError {
            #expect(error.code == .applicationContextChanged)
            #expect(!error.retryable)
        }

        let unknown = try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.error,
                requestID: "request-103",
                payload: AndroidRunnerErrorPayload(
                    runnerInstanceID: "runner-1",
                    code: TrailErrorCode.actionOutcomeUnknown.rawValue,
                    message: "Must remain host-owned.",
                ),
            ),
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.actionResult(
                from: unknown,
                requestID: "request-103",
                runnerInstanceID: "runner-1",
                expectedRequest: request,
            )
        } == .fieldMismatch(field: "runner.error.code"))
    }

    @Test("Keeps control framing at one MiB while perception may use its bounded eight MiB limit")
    func independentlyBoundsPerceptionFrames() throws {
        let perceptionLength = AndroidRunnerPrivateProtocol.maximumControlFrameSize + 1
        let body = Data(repeating: 0x42, count: perceptionLength)
        let frame = try AndroidRunnerPrivateProtocol.frame(
            body: body,
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.decodeFrameLength(Data(frame.prefix(4)))
        } == .frameTooLarge)
        #expect(
            try AndroidRunnerPrivateProtocol.decodeFrameLength(
                Data(frame.prefix(4)),
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            ) == perceptionLength,
        )

        let overLimitHeader = Self.frameHeader(
            length: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize + 1,
        )
        #expect(captureProtocolError {
            _ = try AndroidRunnerPrivateProtocol.decodeFrameLength(
                overLimitHeader,
                maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
            )
        } == .frameTooLarge)
    }

    @Test("Canonical YAML stays aligned with the Swift lifecycle vocabulary")
    func canonicalYAMLMatchesSwift() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let yaml = try String(
            contentsOf: repository.appendingPathComponent(
                "android/Protocol/runner-protocol.yaml",
            ),
            encoding: .utf8,
        )

        for value in [
            "trail-runner-android",
            AndroidRunnerHandshakeExpectation.product,
            AndroidRunnerHandshakeExpectation.platform,
            AndroidRunnerMessageType.handshake,
            AndroidRunnerMessageType.accepted,
            AndroidRunnerMessageType.ping,
            AndroidRunnerMessageType.pong,
            AndroidRunnerMessageType.shutdown,
            AndroidRunnerMessageType.closing,
            AndroidRunnerMessageType.screenGet,
            AndroidRunnerMessageType.screen,
            AndroidRunnerMessageType.perceptionSnapshot,
            AndroidRunnerMessageType.perceptionSnapshotResult,
            AndroidRunnerMessageType.accessibilityTree,
            AndroidRunnerMessageType.accessibilityTreeResult,
            AndroidRunnerMessageType.accessibilityHitTest,
            AndroidRunnerMessageType.accessibilityHitTestResult,
            AndroidRunnerMessageType.clipboardSupport,
            AndroidRunnerMessageType.clipboardSupportResult,
            AndroidRunnerMessageType.clipboardRead,
            AndroidRunnerMessageType.clipboardReadResult,
            AndroidRunnerMessageType.clipboardWrite,
            AndroidRunnerMessageType.clipboardWriteResult,
            AndroidRunnerMessageType.actionPerform,
            AndroidRunnerMessageType.actionPerformed,
            AndroidRunnerMessageType.microphoneSet,
            AndroidRunnerMessageType.microphoneSetResult,
            AndroidRunnerMessageType.microphoneAudio,
            AndroidRunnerMessageType.microphoneAudioResult,
            AndroidRunnerMessageType.microphoneClear,
            AndroidRunnerMessageType.microphoneClearResult,
            AndroidRunnerMessageType.microphoneState,
            AndroidRunnerMessageType.microphoneStateResult,
            AndroidRunnerPush.microphoneChanged.subscription.request,
            AndroidRunnerPush.microphoneChanged.subscription.answer,
            AndroidRunnerPush.microphoneChanged.changedType,
            "requestLimitBytes: \(AndroidRunnerPrivateProtocol.maximumControlFrameSize)",
            "2 to \(AndroidRunnerPrivateProtocol.maximumMicrophoneChunkBytes) bytes",
            "reason (optional, when not active) is app_not_found or routing_refused",
            AndroidRunnerMessageType.error,
            "payload.claims.daemonBootID",
            "payload.claims.sessionID",
            "payload.claims.generationOrdinal",
            "payload.elapsedRealtimeMs",
            "maximumControlBytes: \(AndroidRunnerPrivateProtocol.maximumControlFrameSize)",
            "maximumPerceptionResponseBytes: \(AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize)",
            "maximumToolBytes: \(AndroidRunnerPrivateProtocol.maximumToolFrameSize)",
            "hardInboundBytes: \(AndroidRunnerPrivateProtocol.maximumInboundFrameSize)",
            "maximumIdentityFieldBytes: \(AndroidRunnerPrivateProtocol.maximumIdentityFieldBytes)",
            "maximumRequestIDBytes: \(AndroidRunnerPrivateProtocol.maximumRequestIDBytes)",
            "maximumPerceptionTextBytesPerField: \(PerceptionLimits.maximumTextBytes)",
            "maximumPerceptionAggregateTextBytes: 2097152",
            "maximumAccessibilityNodes: \(AndroidRunnerPrivateProtocol.maximumAccessibilityNodeCount)",
            "maximumAccessibilityDepth: \(AndroidRunnerPrivateProtocol.maximumAccessibilityDepth)",
            "maximumAccessibilityTextBytesPerField: \(AndroidRunnerPrivateProtocol.maximumAccessibilityTextBytesPerField)",
            "maximumAccessibilityAggregateTextBytes: \(AndroidRunnerPrivateProtocol.maximumAccessibilityAggregateTextBytes)",
            "maximumClipboardTextBytes: \(AndroidRunnerPrivateProtocol.maximumClipboardUTF8Bytes)",
        ] {
            #expect(yaml.contains(value), "Missing canonical value: \(value)")
        }
        #expect(yaml.contains("minor: \(AndroidRunnerPrivateProtocol.version.minor)"))
        #expect(!yaml.contains("runner.stream"))
        #expect(!yaml.contains("\n      - protocol_mismatch"))
    }

    private static func geometryPayload() -> AndroidRunnerScreenGeometryPayload {
        AndroidRunnerScreenGeometryPayload(
            viewportInScreenPoints: AndroidRunnerScreenRectPayload(
                x: 0,
                y: 0,
                width: 1080,
                height: 2400,
            ),
            pixelSize: AndroidRunnerScreenPixelSizePayload(width: 1080, height: 2400),
            scale: 1,
            orientation: ScreenOrientation.portrait.rawValue,
            devicePhysicalOrientation: nil,
        )
    }

    private static func node(
        index: Int,
        parentIndex: Int?,
        role: String,
        platformRole: String,
        label: String? = nil,
    ) -> AndroidRunnerPerceptionNodePayload {
        AndroidRunnerPerceptionNodePayload(
            index: index,
            parentIndex: parentIndex,
            role: role,
            platformRole: platformRole,
            accessibilityIdentifier: nil,
            label: label,
            title: nil,
            value: nil,
            placeholder: nil,
            frameInScreenPoints: AndroidRunnerScreenRectPayload(
                x: 0,
                y: 0,
                width: 1080,
                height: 2400,
            ),
            enabled: true,
            focused: nil,
            selected: nil,
        )
    }

    private static func perceptionBody(
        payload: AndroidRunnerPerceptionSnapshotPayload,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: AndroidRunnerMessageType.perceptionSnapshotResult,
                requestID: "perception-1",
                payload: payload,
            ),
            maximumBodySize: AndroidRunnerPrivateProtocol.maximumPerceptionFrameSize,
        )
    }

    /// Uses the full 16 KiB per-field allowance while proving the aggregate includes
    /// platform roles and the truncation reason as well as node labels.
    private static func aggregateTextPayload(
        delta: Int,
    ) -> AndroidRunnerPerceptionSnapshotPayload {
        let nodeCount = 128
        let platformRoleBytesPerNode = 1
        let truncationReasonBytes = 1
        let finalLabelBytes = AndroidRunnerPrivateProtocol.maximumPerceptionAggregateTextBytes
            - (nodeCount - 1) * PerceptionLimits.maximumTextBytes
            - nodeCount * platformRoleBytesPerNode
            - truncationReasonBytes
            + delta
        let nodes = (0 ..< nodeCount).map { index in
            Self.node(
                index: index,
                parentIndex: index == 0 ? nil : 0,
                role: index == 0 ? "application" : "text",
                platformRole: "r",
                label: String(
                    repeating: "x",
                    count: index == nodeCount - 1
                        ? finalLabelBytes
                        : PerceptionLimits.maximumTextBytes,
                ),
            )
        }
        return AndroidRunnerPerceptionSnapshotPayload(
            runnerInstanceID: "runner-1",
            applicationID: "app.vivaz.sample",
            geometry: Self.geometryPayload(),
            nodes: nodes,
            truncated: true,
            truncationReason: "r",
        )
    }

    private static func frameHeader(length: Int) -> Data {
        var encoded = UInt32(length).bigEndian
        return Data(bytes: &encoded, count: MemoryLayout<UInt32>.size)
    }

    private func instanceResponse(
        type: String,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: AndroidRunnerPrivateProtocol.version,
                type: type,
                requestID: requestID,
                payload: AndroidRunnerInstancePayload(runnerInstanceID: runnerInstanceID),
            ),
        )
    }

    private func captureProtocolError(
        _ operation: () throws -> Void,
    ) -> AndroidRunnerPrivateProtocolError? {
        do {
            try operation()
            return nil
        } catch let error as AndroidRunnerPrivateProtocolError {
            return error
        } catch {
            return nil
        }
    }
}

private struct Fixture {
    static let runnerChallenge = "Y2hhbGxlbmdlLWJ5dGVzLTAxMjM0NTY3ODlhYmNkZWY="
    let secret = Data((0 ..< 32).map(UInt8.init))
    let expectation: AndroidRunnerHandshakeExpectation

    init(
        deviceID: DeviceID? = nil
    ) throws {
        expectation = try AndroidRunnerHandshakeExpectation(
            buildIdentity: "build-1",
            artifactGeneration: "generation-1",
            generationToken: GenerationToken(
                daemonBootID: "daemon-boot-1",
                deviceID: deviceID ?? DeviceID(
                    namespace: .androidEmulator,
                    nativeIdentifier: "Pixel_8_API_36",
                ),
                bootIdentity: "boot-1",
                ordinal: 7,
                sessionID: "session-1",
            ),
            nonce: "nonce-1",
        )
    }

    var validClaims: AndroidRunnerHandshakeClaims {
        AndroidRunnerHandshakeClaims(
            product: AndroidRunnerHandshakeExpectation.product,
            platform: AndroidRunnerHandshakeExpectation.platform,
            protocolVersion: expectation.protocolVersion,
            buildIdentity: expectation.buildIdentity,
            artifactGeneration: expectation.artifactGeneration,
            daemonBootID: expectation.generationToken.daemonBootID,
            deviceID: expectation.deviceID.rawValue,
            bootIdentity: expectation.bootIdentity,
            sessionID: expectation.generationToken.sessionID,
            generationOrdinal: expectation.generationToken.ordinal,
            runnerInstanceID: "runner-1",
            nonce: expectation.nonce,
            runnerChallenge: Fixture.runnerChallenge,
        )
    }

    func handshakePayload(
        claims: AndroidRunnerHandshakeClaims,
        authenticationSecret: Data? = nil,
    ) throws -> AndroidRunnerHandshakePayload {
        try AndroidRunnerHandshakePayload(
            claims: claims,
            authentication: AndroidRunnerPrivateProtocol.authentication(
                for: claims,
                secret: authenticationSecret ?? secret,
            ),
        )
    }

    func handshakeBody(
        claims: AndroidRunnerHandshakeClaims,
        envelopeVersion: ProtocolVersion = AndroidRunnerPrivateProtocol.version,
        authenticationSecret: Data? = nil,
    ) throws -> Data {
        try AndroidRunnerPrivateProtocol.encode(
            AndroidRunnerEnvelope(
                version: envelopeVersion,
                type: AndroidRunnerMessageType.handshake,
                requestID: nil,
                payload: handshakePayload(
                    claims: claims,
                    authenticationSecret: authenticationSecret,
                ),
            ),
        )
    }

    func claims(
        mismatching mismatch: AndroidRunnerPrivateProtocolTests.HandshakeMismatch,
    ) -> AndroidRunnerHandshakeClaims {
        let valid = validClaims
        return AndroidRunnerHandshakeClaims(
            product: mismatch == .product ? "wrong.product" : valid.product,
            platform: mismatch == .platform ? "wrong-platform" : valid.platform,
            protocolVersion: mismatch == .protocolMajor
                ? ProtocolVersion(major: 2, minor: 0)
                : mismatch == .protocolMinor
                ? ProtocolVersion(major: 0, minor: 3)
                : valid.protocolVersion,
            buildIdentity: mismatch == .buildIdentity ? "wrong-build" : valid.buildIdentity,
            artifactGeneration: mismatch == .artifactGeneration
                ? "wrong-generation" : valid.artifactGeneration,
            daemonBootID: mismatch == .daemonBootID
                ? "wrong-daemon-boot" : valid.daemonBootID,
            deviceID: mismatch == .deviceID
                ? "android-emulator:Wrong" : valid.deviceID,
            bootIdentity: mismatch == .bootIdentity ? "wrong-boot" : valid.bootIdentity,
            sessionID: mismatch == .sessionID ? "wrong-session" : valid.sessionID,
            generationOrdinal: mismatch == .generationOrdinal
                ? valid.generationOrdinal + 1 : valid.generationOrdinal,
            runnerInstanceID: valid.runnerInstanceID,
            nonce: mismatch == .nonce ? "wrong-nonce" : valid.nonce,
            runnerChallenge: valid.runnerChallenge,
        )
    }

    func replacing(
        _ claims: AndroidRunnerHandshakeClaims,
        buildIdentity: String,
    ) -> AndroidRunnerHandshakeClaims {
        AndroidRunnerHandshakeClaims(
            product: claims.product,
            platform: claims.platform,
            protocolVersion: claims.protocolVersion,
            buildIdentity: buildIdentity,
            artifactGeneration: claims.artifactGeneration,
            daemonBootID: claims.daemonBootID,
            deviceID: claims.deviceID,
            bootIdentity: claims.bootIdentity,
            sessionID: claims.sessionID,
            generationOrdinal: claims.generationOrdinal,
            runnerInstanceID: claims.runnerInstanceID,
            nonce: claims.nonce,
            runnerChallenge: claims.runnerChallenge,
        )
    }
}
