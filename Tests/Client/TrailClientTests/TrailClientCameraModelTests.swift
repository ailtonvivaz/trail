import Foundation
import Testing
@testable import TrailClient

@Suite("TrailClient Camera models")
struct TrailClientCameraModelTests {
    @Test("file and webcam sources enforce their disjoint payloads")
    func validatesSourceShape() throws {
        let image = try CameraSource(kind: .image, path: "/tmp/frame.png", fit: .cover)
        #expect(image.path == "/tmp/frame.png")
        #expect(image.webcamID == nil)
        #expect(image.fit == .cover)

        let webcam = try CameraSource(kind: .webcam, webcamID: "camera-built-in")
        #expect(webcam.path == nil)
        #expect(webcam.webcamID == "camera-built-in")

        #expect(throws: TrailClientError.self) {
            _ = try CameraSource(kind: .video)
        }
        #expect(throws: TrailClientError.self) {
            _ = try CameraSource(kind: .webcam, path: "/tmp/not-a-webcam.mov")
        }
        #expect(throws: TrailClientError.self) {
            _ = try CameraSource(
                kind: .image,
                path: "/tmp/frame.png",
                webcamID: "contradictory",
            )
        }
    }

    @Test("Camera selection requires one canonical application identity")
    func validatesApplicationIdentity() throws {
        let source = try CameraSource(kind: .webcam)
        let selection = try CameraSourceSelection(
            source: source,
            applicationID: "com.example.Sample",
        )
        #expect(selection.applicationID == "com.example.Sample")

        #expect(throws: TrailClientError.self) {
            _ = try CameraSourceSelection(source: source, applicationID: " com.example.Sample")
        }
        #expect(throws: TrailClientError.self) {
            _ = try CameraSourceSelection(source: source, applicationID: "")
        }
    }

    @Test("mirror defaults per kind and an old payload without it decodes to the default")
    func mirrorDefaultsPerKind() throws {
        #expect(try CameraSource(kind: .webcam).mirror)
        #expect(try !CameraSource(kind: .image, path: "/tmp/frame.png").mirror)
        #expect(try !CameraSource(kind: .video, path: "/tmp/clip.mov").mirror)
        #expect(try !CameraSource(kind: .webcam, mirror: false).mirror)
        #expect(try CameraSource(kind: .image, path: "/tmp/frame.png", mirror: true).mirror)

        let decoder = JSONDecoder()
        let oldWebcam = try decoder.decode(CameraSource.self, from: Data(#"{"kind":"webcam","fit":"cover"}"#.utf8))
        #expect(oldWebcam.mirror)
        let oldImage = try decoder.decode(
            CameraSource.self,
            from: Data(#"{"kind":"image","path":"/tmp/frame.png","fit":"contain"}"#.utf8)
        )
        #expect(!oldImage.mirror)
        let explicit = try decoder.decode(
            CameraSource.self,
            from: Data(#"{"kind":"webcam","fit":"cover","mirror":false}"#.utf8)
        )
        #expect(!explicit.mirror)
        let roundTrip = try decoder.decode(CameraSource.self, from: JSONEncoder().encode(explicit))
        #expect(roundTrip == explicit)
    }

    @Test("Camera Codable decoding cannot bypass source or application validation")
    func decodingReusesCanonicalValidation() throws {
        let valid = Data(#"{"source":{"kind":"image","path":"/tmp/frame.png","fit":"contain"},"applicationId":"com.example.Sample"}"#.utf8)
        let selection = try JSONDecoder().decode(CameraSourceSelection.self, from: valid)
        #expect(selection.source.kind == .image)
        #expect(selection.applicationID == "com.example.Sample")

        let invalidApplication = Data(#"{"source":{"kind":"webcam","fit":"cover"},"applicationId":" com.example.Sample"}"#.utf8)
        #expect(throws: TrailClientError.self) {
            _ = try JSONDecoder().decode(CameraSourceSelection.self, from: invalidApplication)
        }

        let invalidSource = Data(#"{"source":{"kind":"video","fit":"contain"},"applicationId":"com.example.Sample"}"#.utf8)
        #expect(throws: TrailClientError.self) {
            _ = try JSONDecoder().decode(CameraSourceSelection.self, from: invalidSource)
        }
    }

    @Test("Camera JSON uses stable wire keys and exposes unsupported cold boot explicitly")
    func stableJSONShape() throws {
        let result = try CameraDescriptionResult(
            deviceID: "ios-simulator:camera",
            sessionID: "session-camera",
            generation: 9,
            description: CameraCapabilityDescription(
                supportedSources: [.image, .video, .webcam],
                requiresColdBoot: [],
                coldBootPolicy: .unsupported,
                appliesOn: .immediate,
                surfaces: [
                    .init(id: "preview", supported: true),
                    .init(id: "picker", supported: false, note: "Outside the current surface."),
                ],
                previewOrigin: .deviceFrame,
                frame: CameraFrameGeometry(
                    width: 1080,
                    height: 1440,
                    safeArea: .init(x: 210, y: 0, width: 660, height: 1440),
                    source: .trailCanonical,
                ),
                runtime: CameraRuntimeSnapshot(
                    state: .pending,
                    pendingSource: CameraSource(kind: .image, path: "/tmp/frame.png"),
                    applicationID: "com.example.Sample",
                ),
            ),
            metadata: .init(protocolVersion: .current, correlationID: "camera-model-test"),
        )

        let data = try JSONEncoder().encode(result)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["deviceId"] as? String == "ios-simulator:camera")
        #expect(object["sessionId"] as? String == "session-camera")
        let description = try #require(object["description"] as? [String: Any])
        #expect(description["coldBootPolicy"] as? String == "unsupported")
        #expect((description["requiresColdBoot"] as? [String])?.isEmpty == true)
        #expect(description["previewOrigin"] as? String == "device-frame")
        let surfaces = try #require(description["surfaces"] as? [[String: Any]])
        #expect(surfaces.map { $0["id"] as? String } == ["preview", "picker"])
        let frame = try #require(description["frame"] as? [String: Any])
        #expect(frame["width"] as? Int == 1080)
        #expect(frame["height"] as? Int == 1440)
        #expect(frame["source"] as? String == "trail-canonical")
        let runtime = try #require(description["runtime"] as? [String: Any])
        #expect(runtime["applicationId"] as? String == "com.example.Sample")
    }

    @Test("Android Camera JSON preserves cold-boot guidance and injected-source geometry")
    func androidJSONShape() throws {
        let model = CameraCapabilityDescription(
            supportedSources: CameraSourceKind.allCases,
            requiresColdBoot: [.video, .webcam],
            coldBootPolicy: .userApprovalRequired,
            coldBootHint: "-camera-back imagefile:/tmp/trail/source.png",
            appliesOn: .nextCameraOpen,
            previewOrigin: .injectedSource,
            frame: .init(
                width: 640,
                height: 480,
                safeArea: .init(x: 0, y: 0, width: 360, height: 480),
                source: .platformDictated,
            ),
            runtime: .init(state: .pending),
        )

        let data = try JSONEncoder().encode(model)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["coldBootPolicy"] as? String == "user-approval-required")
        #expect(object["coldBootHint"] as? String == "-camera-back imagefile:/tmp/trail/source.png")
        #expect(object["appliesOn"] as? String == "next-camera-open")
        #expect(object["previewOrigin"] as? String == "injected-source")
        #expect(object["requiresColdBoot"] as? [String] == ["video", "webcam"])
        let frame = try #require(object["frame"] as? [String: Any])
        #expect(frame["source"] as? String == "platform-dictated")
    }

    @Test("transaction committed includes unchanged and rejects rollback states")
    func transactionCommittedSemantics() {
        let runtime = CameraRuntimeSnapshot(state: .off)
        #expect(CameraTransactionReport(
            operation: .clear,
            disposition: .committed,
            previous: runtime,
            current: runtime,
        ).committed)
        #expect(CameraTransactionReport(
            operation: .clear,
            disposition: .unchanged,
            previous: runtime,
            current: runtime,
        ).committed)
        #expect(!CameraTransactionReport(
            operation: .clear,
            disposition: .rollbackFailed,
            previous: runtime,
            current: runtime,
        ).committed)
    }
}
