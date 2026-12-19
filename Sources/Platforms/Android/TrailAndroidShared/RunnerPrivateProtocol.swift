import Crypto
import Foundation
import TrailRuntime

/// Canonical message names for the Android Runner's private, versioned control channel.
///
/// These constants intentionally live beside `android/Protocol/runner-protocol.yaml` so
/// the host and Kotlin codecs can be checked for drift without sharing implementation code.
enum AndroidRunnerMessageType {
    static let handshake = "runner.handshake"
    static let accepted = "runner.accepted"
    static let ping = "runner.ping"
    static let pong = "runner.pong"
    static let shutdown = "runner.shutdown"
    static let closing = "runner.closing"
    static let screenGet = "runner.screen.get"
    static let screen = "runner.screen"
    static let perceptionSnapshot = "runner.perception.snapshot"
    static let perceptionSnapshotResult = "runner.perception.snapshot-result"
    static let accessibilityTree = "runner.accessibility.tree"
    static let accessibilityTreeResult = "runner.accessibility.tree-result"
    static let accessibilityHitTest = "runner.accessibility.hit-test"
    static let accessibilityHitTestResult = "runner.accessibility.hit-test-result"
    static let screenReaderEvents = "runner.screen-reader.events"
    static let screenReaderEventsResult = "runner.screen-reader.events-result"
    static let screenReaderFocus = "runner.screen-reader.focus"
    static let screenReaderFocusResult = "runner.screen-reader.focus-result"
    static let clipboardSupport = "runner.clipboard.support"
    static let clipboardSupportResult = "runner.clipboard.support-result"
    static let clipboardRead = "runner.clipboard.read"
    static let clipboardReadResult = "runner.clipboard.read-result"
    static let clipboardWrite = "runner.clipboard.write"
    static let clipboardWriteResult = "runner.clipboard.write-result"
    /// System locale list through the shell bridge.
    static let regionalLocalesRead = "runner.regional.locales.read"
    static let regionalLocalesReadResult = "runner.regional.locales.read-result"
    static let regionalLocalesWrite = "runner.regional.locales.write"
    static let regionalLocalesWriteResult = "runner.regional.locales.write-result"
    /// Languages and time zones the device offers in Settings.
    static let regionalSupportedRead = "runner.regional.supported.read"
    static let regionalSupportedReadResult = "runner.regional.supported.read-result"
    /// Play Services fused provider in mock mode, fed by the Runner.
    static let locationFusedMockSet = "runner.location.fused-mock.set"
    static let locationFusedMockSetResult = "runner.location.fused-mock.set-result"
    static let locationFusedMockClear = "runner.location.fused-mock.clear"
    static let locationFusedMockClearResult = "runner.location.fused-mock.clear-result"
    /// The Runner as the device's microphone (a loop-back audio policy), fed with the host's audio.
    static let microphoneSet = "runner.microphone.set"
    static let microphoneSetResult = "runner.microphone.set-result"
    static let microphoneAudio = "runner.microphone.audio"
    static let microphoneAudioResult = "runner.microphone.audio-result"
    static let microphoneStream = "runner.microphone.stream"
    static let microphoneStreamResult = "runner.microphone.stream-result"
    static let microphoneClear = "runner.microphone.clear"
    static let microphoneClearResult = "runner.microphone.clear-result"
    static let microphoneState = "runner.microphone.state"
    static let microphoneStateResult = "runner.microphone.state-result"
    // The pushes and their subscribes: `AndroidRunnerPush`.
    static let actionPerform = "runner.action.perform"
    static let actionPerformed = "runner.action.performed"
    static let pointerPerform = "runner.pointer.perform"
    static let pointerPerformed = "runner.pointer.performed"
    static let error = "runner.error"
}

package enum AndroidRunnerPrivateProtocolError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidSecret
    case malformedFrame
    case frameTooLarge
    case authenticationFailed
    case fieldMismatch(field: String)
    case unexpectedMessage(expected: String, actual: String)
    case requestMismatch
    case runnerInstanceMismatch

    package var description: String {
        switch self {
        case .invalidSecret:
            "The private Android Runner secret must contain at least 256 bits."
        case .malformedFrame:
            "The private Android Runner frame is malformed."
        case .frameTooLarge:
            "The private Android Runner frame exceeds its size limit."
        case .authenticationFailed:
            "The private Android Runner handshake could not be authenticated."
        case let .fieldMismatch(field):
            "The private Android Runner handshake does not match \(field)."
        case let .unexpectedMessage(expected, actual):
            "Expected private Android Runner message \(expected), received \(actual)."
        case .requestMismatch:
            "The private Android Runner response does not match its request."
        case .runnerInstanceMismatch:
            "The private Android Runner response came from another Runner instance."
        }
    }

    package var trailError: TrailError {
        switch self {
        case .invalidSecret:
            TrailError(code: .invalidArgument, message: description)
        case .authenticationFailed:
            TrailError(code: .unauthenticated, message: description)
        case .fieldMismatch, .runnerInstanceMismatch:
            TrailError(code: .runnerIncompatible, message: description)
        case .malformedFrame, .frameTooLarge, .unexpectedMessage, .requestMismatch:
            TrailError(code: .protocolMismatch, message: description)
        }
    }
}

struct AndroidRunnerHandshakeClaims: Codable, Sendable, Hashable {
    let product: String
    let platform: String
    let protocolVersion: ProtocolVersion
    let buildIdentity: String
    let artifactGeneration: String
    let daemonBootID: String
    let deviceID: String
    let bootIdentity: String
    let sessionID: String
    let generationOrdinal: UInt64
    let runnerInstanceID: String
    let nonce: String
    /// Fresh random bytes (base64) the Runner draws for each accepted connection. The host answers
    /// with `AndroidRunnerAcceptedPayload.proof`, so the Runner never serves a client that lacks
    /// the one-shot secret. Covered by the handshake HMAC like every other claim.
    let runnerChallenge: String
}

/// The host's proof, carried by `runner.accepted`.
struct AndroidRunnerAcceptedPayload: Codable, Sendable, Hashable {
    let proof: String
}

struct AndroidRunnerHandshakePayload: Codable, Sendable, Hashable {
    let claims: AndroidRunnerHandshakeClaims
    let authentication: String
}

struct AndroidRunnerEmptyPayload: Codable, Sendable, Hashable {}

struct AndroidRunnerInstancePayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
}

/// Wire projection of `ScreenRect`. The private protocol deliberately carries plain values,
/// then rebuilds the Runtime type at the host boundary so a malformed guest response cannot
/// bypass its invariants.
struct AndroidRunnerScreenRectPayload: Codable, Sendable, Hashable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double
}

/// Wire projection of `ScreenPixelSize`.
struct AndroidRunnerScreenPixelSizePayload: Codable, Sendable, Hashable {
    let width: Int
    let height: Int
}

/// Exact wire projection of `ScreenGeometry`.
struct AndroidRunnerScreenGeometryPayload: Codable, Sendable, Hashable {
    let viewportInScreenPoints: AndroidRunnerScreenRectPayload
    let pixelSize: AndroidRunnerScreenPixelSizePayload?
    let scale: Double
    let orientation: String
    let devicePhysicalOrientation: String?
    /// `Surface.ROTATION_*` of the default display: the interface's turn on the
    /// panel, which an app that keeps one orientation holds apart from the physical orientation.
    var surfaceRotation: Int? = nil
    /// The display's official corner radii in upright pixels.
    var cornerRadii: AndroidRunnerScreenCornerRadiiPayload? = nil
}

/// Wire projection of `ScreenCornerRadii`.
struct AndroidRunnerScreenCornerRadiiPayload: Codable, Sendable, Hashable {
    let topLeft: Double
    let topRight: Double
    let bottomRight: Double
    let bottomLeft: Double
}

struct AndroidRunnerScreenPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let geometry: AndroidRunnerScreenGeometryPayload
}

struct AndroidRunnerPerceptionRequestPayload: Codable, Sendable, Hashable {
    let applicationID: String
}

/// Wire projection of `PlatformPerceptionNode`.
struct AndroidRunnerPerceptionNodePayload: Codable, Sendable, Hashable {
    let index: Int
    let parentIndex: Int?
    let role: String
    let platformRole: String
    let accessibilityIdentifier: String?
    let label: String?
    let title: String?
    let value: String?
    let placeholder: String?
    let frameInScreenPoints: AndroidRunnerScreenRectPayload
    let enabled: Bool
    let focused: Bool?
    let selected: Bool?
    /// Heading and check state. Absent = not observed.
    var heading: Bool? = nil
    var checkable: Bool? = nil
    var checked: Bool? = nil
    /// Package of a system dialog over the application; only on a `window` node.
    var systemOwner: String? = nil
    /// Scroll semantics; `canScroll*` only on a scrollable node.
    var scrollable: Bool? = nil
    var canScrollForward: Bool? = nil
    var canScrollBackward: Bool? = nil
}

/// Exact wire projection of `PlatformPerceptionObservation` plus the fenced Runner identity.
struct AndroidRunnerPerceptionSnapshotPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let applicationID: String
    let geometry: AndroidRunnerScreenGeometryPayload
    let nodes: [AndroidRunnerPerceptionNodePayload]
    let truncated: Bool
    let truncationReason: String?
    /// An input method window is up. Its area is the frame of the `keyboard` node; its keys are
    /// never sent.
    var keyboardVisible: Bool = false
}

package struct AndroidRunnerAccessibilityNode: Sendable, Hashable {
    package let index: Int
    package let parentIndex: Int?
    package let depth: Int
    package let role: String?
    package let subrole: String?
    package let label: String?
    package let identifier: String?
    package let value: String?
    package let help: String?
    package let placeholder: String?
    package let roleDescription: String?
    package let frameInScreenPoints: ScreenRect?
    package let enabled: Bool?
    package let focused: Bool?
    package let selected: Bool?
    package let traitsRaw: UInt64?
    package let secure: Bool
    package var heading: Bool? = nil
    package var checkable: Bool? = nil
    package var checked: Bool? = nil
    package var className: String? = nil
    package var packageName: String? = nil
}

package struct AndroidRunnerAccessibilitySnapshot: Sendable, Hashable {
    package let geometry: ScreenGeometry
    package let nodes: [AndroidRunnerAccessibilityNode]
    package var applicationID: String? = nil
    package var truncationReason: String? = nil

    package init(
        geometry: ScreenGeometry,
        nodes: [AndroidRunnerAccessibilityNode],
        applicationID: String? = nil,
        truncationReason: String? = nil
    ) {
        self.geometry = geometry
        self.nodes = nodes
        self.applicationID = applicationID
        self.truncationReason = truncationReason
    }
}

package struct AndroidRunnerAccessibilityHitTest: Sendable, Hashable {
    package let geometry: ScreenGeometry
    package let node: AndroidRunnerAccessibilityNode?

    package init(geometry: ScreenGeometry, node: AndroidRunnerAccessibilityNode?) {
        self.geometry = geometry
        self.node = node
    }
}

package protocol AndroidRunnerAccessibilityToolsConnection: Sendable {
    func supportsAccessibilityTools() async throws -> Bool

    func captureAccessibilityTree(
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilitySnapshot

    func hitTestAccessibility(
        at point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) async throws -> AndroidRunnerAccessibilityHitTest
}

package extension AndroidRunnerAccessibilityToolsConnection {
    func supportsAccessibilityTools() async throws -> Bool { true }
}

package protocol AndroidRunnerClipboardToolsConnection: Sendable {
    func supportsClipboardTools() async throws -> Bool

    func supportsClipboardWrite() async throws -> Bool

    func readClipboard() async throws -> String

    @discardableResult
    func writeClipboard(_ text: String) async throws -> Int
}

package extension AndroidRunnerClipboardToolsConnection {
    func supportsClipboardTools() async throws -> Bool { true }

    func supportsClipboardWrite() async throws -> Bool { true }
}

/// The languages and time zones the device itself offers, so a picker lists nothing the device refuses.
package struct AndroidRunnerRegionalSupported: Sendable, Equatable {
    /// BCP 47 tags the system is translated to, without extensions or pseudo-locales.
    package let languages: [String]
    /// IANA ids of the ICU canonical-location zones.
    package let timeZones: [String]

    package init(languages: [String], timeZones: [String]) {
        self.languages = languages
        self.timeZones = timeZones
    }
}

package protocol AndroidRunnerRegionalToolsConnection: Sendable {
    /// Whether the Runner answers the regional bridge (older Runners have no shell bridge).
    func supportsRegionalTools() async throws -> Bool

    /// The device's system locales, BCP 47, in preference order.
    func readLocales() async throws -> [String]
    /// Sets the system locales; returns them as the device reads them back.
    func writeLocales(_ languages: [String]) async throws -> [String]
    /// The languages and time zones the device offers; they do not change while it is up.
    func readSupportedRegional() async throws -> AndroidRunnerRegionalSupported
}

package extension AndroidRunnerRegionalToolsConnection {
    func supportsRegionalTools() async throws -> Bool { true }
}

/// What the Play Services fused provider did with a simulated place.
package struct AndroidRunnerFusedMockResult: Sendable, Equatable {
    /// True while the fused provider reports only the simulated place.
    package let active: Bool
    /// `play_services_unavailable` or `mock_mode_refused` when not active after a set.
    package let reason: String?

    package init(active: Bool, reason: String? = nil) {
        self.active = active
        self.reason = reason
    }
}

/// The Runner's mock mode for the Play Services fused provider, which Google Maps and most apps
/// read instead of the framework providers the host's test providers replace (S-A2d).
package protocol AndroidRunnerFusedMockLocationConnection: Sendable {
    /// First call turns mock mode on; later calls move the place. The Runner feeds it every second.
    func setFusedMockLocation(latitude: Double, longitude: Double) async throws -> AndroidRunnerFusedMockResult
    /// Idempotent; mock mode off.
    func clearFusedMockLocation() async throws -> AndroidRunnerFusedMockResult
}

struct AndroidRunnerFusedMockSetPayload: Codable, Sendable, Hashable {
    let latitude: Double
    let longitude: Double
}

struct AndroidRunnerFusedMockResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let active: Bool
    let reason: String?
}

/// What the Runner did with a microphone set or clear.
package struct AndroidRunnerMicrophoneResult: Sendable, Equatable {
    /// True while the app's recordings read what the Runner plays.
    package let active: Bool
    /// `app_not_found` or `routing_refused` when not active after a set.
    package let reason: String?

    package init(active: Bool, reason: String? = nil) {
        self.active = active
        self.reason = reason
    }
}

/// The app's microphone as the Runner sees it.
package struct AndroidRunnerMicrophoneState: Sendable, Equatable {
    package let active: Bool
    /// True while anything on the device records.
    package let recording: Bool
    /// Recordings started on the device since the last set, so a start and stop between two reads is not lost.
    package let recordings: Int

    package init(active: Bool, recording: Bool, recordings: Int) {
        self.active = active
        self.recording = recording
        self.recordings = recordings
    }
}

/// The Runner's virtual microphone: a loop-back audio policy over the device's capture sources,
/// playing silence until something records and then the host's audio from its start.
package protocol AndroidRunnerMicrophoneConnection: Sendable {
    /// Replaces the audio length and the loop flag (`packageName` must be installed); `audioBytes` 0 is silence. The audio
    /// follows with `appendMicrophoneAudio`.
    func setMicrophone(packageName: String, audioBytes: Int, loop: Bool) async throws -> AndroidRunnerMicrophoneResult
    /// The next chunk of the audio of the last set; false when it does not continue it.
    func appendMicrophoneAudio(offset: Int, chunk: Data) async throws -> Bool
    /// Makes the Runner play audio as `streamMicrophoneAudio` brings it.
    func setLiveMicrophone(packageName: String) async throws -> AndroidRunnerMicrophoneResult
    /// Live audio for a live set; false without one.
    func streamMicrophoneAudio(_ chunk: Data) async throws -> Bool
    /// Idempotent; the device records its own input again.
    func clearMicrophone() async throws -> AndroidRunnerMicrophoneResult
    func microphoneState() async throws -> AndroidRunnerMicrophoneState
}

struct AndroidRunnerMicrophoneSetPayload: Codable, Sendable, Hashable {
    let packageName: String
    let audioBytes: Int
    let loop: Bool
    /// The audio arrives with `runner.microphone.stream`, played as it comes.
    let live: Bool
}

struct AndroidRunnerMicrophoneStreamPayload: Codable, Sendable, Hashable {
    let audioBase64: String
}

struct AndroidRunnerMicrophoneAudioPayload: Codable, Sendable, Hashable {
    let offset: Int
    let audioBase64: String
}

struct AndroidRunnerMicrophoneResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let active: Bool
    let reason: String?
}

struct AndroidRunnerMicrophoneAudioResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let accepted: Bool
}

struct AndroidRunnerMicrophoneStatePayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let active: Bool
    let recording: Bool
    let recordings: Int
}

struct AndroidRunnerRegionalLocalesPayload: Codable, Sendable, Hashable {
    let languages: [String]
}

struct AndroidRunnerRegionalLocalesResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let languages: [String]
}

struct AndroidRunnerRegionalSupportedResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let languages: [String]
    let timeZones: [String]
}

struct AndroidRunnerAccessibilityTreeRequestPayload: Codable, Sendable, Hashable {
    let maximumNodeCount: Int
    let maximumDepth: Int
}

struct AndroidRunnerAccessibilityHitTestRequestPayload: Codable, Sendable, Hashable {
    let x: Double
    let y: Double
    let maximumNodeCount: Int
    let maximumDepth: Int
}

struct AndroidRunnerAccessibilityNodePayload: Codable, Sendable, Hashable {
    let index: Int
    let parentIndex: Int?
    let depth: Int
    let role: String?
    let subrole: String?
    let label: String?
    let identifier: String?
    let value: String?
    let help: String?
    let placeholder: String?
    let roleDescription: String?
    let frameInScreenPoints: AndroidRunnerScreenRectPayload?
    let enabled: Bool?
    let focused: Bool?
    let selected: Bool?
    let traitsRaw: UInt64?
    let secure: Bool
    /// Heading and check state. Absent = not observed.
    var heading: Bool? = nil
    var checkable: Bool? = nil
    var checked: Bool? = nil
    /// Android class name and owning package. Absent = not reported.
    var className: String? = nil
    var packageName: String? = nil
}

struct AndroidRunnerAccessibilityTreePayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let geometry: AndroidRunnerScreenGeometryPayload
    let nodes: [AndroidRunnerAccessibilityNodePayload]
    /// Package of the active window.
    var applicationID: String? = nil
    /// `node_limit` or `depth_limit` when a bound cut the tree.
    var truncationReason: String? = nil
}

struct AndroidRunnerAccessibilityHitTestPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let geometry: AndroidRunnerScreenGeometryPayload
    let node: AndroidRunnerAccessibilityNodePayload?
}

struct AndroidRunnerClipboardWritePayload: Codable, Sendable, Hashable {
    let textBase64: String
}

struct AndroidRunnerClipboardSupportPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let read: Bool
    let write: Bool
}

struct AndroidRunnerClipboardToolsSupport: Sendable, Hashable {
    let read: Bool
    let write: Bool
}

/// On the wire, entry times and the read itself share Android's elapsed realtime clock.
struct AndroidRunnerJournalBatch: Codable, Sendable {
    let runnerInstanceID: String
    let elapsedRealtimeMs: Int64
    let entries: [AndroidRunnerScreenReaderEvents.Entry]
    let next: UInt64
    let focus: AndroidRunnerScreenReaderEvents.Focus?
}

/// The screen reader's journal after the connection has mapped entry times to host epoch milliseconds.
package struct AndroidRunnerScreenReaderEvents: Codable, Sendable, Hashable {
    package struct Entry: Codable, Sendable, Hashable {
        package let mark: UInt64
        /// `utterance`, or an announcement kind (announcement, liveRegion, paneTitle, screenChanged).
        package let kind: String
        package let text: String
        package var timeMs: Int64
        /// TalkBack's id for one piece of feedback (`talkback_<n>`); utterances only.
        package let group: String?
        package let priority: String?
        package let packageName: String?
        package let interrupted: Bool?
        /// When the forwarded voice began playback, if the engine reported it.
        package var startTimeMs: Int64? = nil
        /// When the voice stopped saying an utterance, at its end or cut short; nil while it is said.
        package var endTimeMs: Int64?
    }

    package struct Focus: Codable, Sendable, Hashable {
        package let left: Int
        package let top: Int
        package let right: Int
        package let bottom: Int
        package let text: String?
        package let viewID: String?
        package let packageName: String?
    }

    let runnerInstanceID: String
    package let entries: [Entry]
    package let next: UInt64
    package let focus: Focus?
}

private struct AndroidRunnerScreenReaderEventsRequest: Codable, Sendable, Hashable {
    let since: UInt64?
}

/// The Runner's screen reader journal, through the Session.
package protocol AndroidRunnerScreenReaderConnection: Sendable {
    func screenReaderEvents(since: UInt64?) async throws -> AndroidRunnerScreenReaderEvents
    /// Accessibility focus on what TalkBack would focus under `point`; false when nothing is.
    func focusScreenReader(at point: NormalizedPoint) async throws -> Bool
}

private struct AndroidRunnerScreenReaderFocusResult: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let focused: Bool
}

extension AndroidRunnerPrivateProtocol {
    static func screenReaderEventsBody(requestID: String, since: UInt64?) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.screenReaderEvents,
            requestID: requestID,
            payload: AndroidRunnerScreenReaderEventsRequest(since: since),
        )
    }

    static func screenReaderFocusBody(requestID: String, point: NormalizedPoint) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.screenReaderFocus,
            requestID: requestID,
            payload: AndroidRunnerNormalizedPointPayload(x: point.x, y: point.y),
        )
    }

    static func screenReaderFocused(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> Bool {
        try throwRemoteErrorIfPresent(body: body, requestID: requestID, runnerInstanceID: runnerInstanceID)
        let envelope: AndroidRunnerEnvelope<AndroidRunnerScreenReaderFocusResult> = try decode(
            body,
            maximumBodySize: maximumToolFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.screenReaderFocusResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return envelope.payload.focused
    }

    static func screenReaderEvents(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> AndroidRunnerJournalBatch {
        try throwRemoteErrorIfPresent(body: body, requestID: requestID, runnerInstanceID: runnerInstanceID)
        let envelope: AndroidRunnerEnvelope<AndroidRunnerJournalBatch> = try decode(
            body,
            maximumBodySize: maximumToolFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.screenReaderEventsResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return envelope.payload
    }
}

struct AndroidRunnerClipboardReadPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let textBase64: String
}

struct AndroidRunnerClipboardWriteResultPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let byteCount: Int
}

struct AndroidRunnerElementTargetPayload: Codable, Sendable, Hashable {
    let accessibilityIdentifier: String?
    let label: String?
    let title: String?
    let text: String?
    let role: String?
    let ordinal: Int?
}

struct AndroidRunnerNormalizedPointPayload: Codable, Sendable, Hashable {
    let x: Double
    let y: Double
}

/// Strict wire union for every physical and element-based R3 input action.
///
/// Fields that do not belong to the selected `(scope, kind)` pair must be absent. The host and
/// Runner both validate that invariant before dispatch, keeping malformed requests on the known
/// pre-mutation side of the protocol boundary.
struct AndroidRunnerActionRequestPayload: Codable, Sendable, Hashable {
    let actionID: String
    let scope: String
    let kind: String
    let applicationID: String?
    let target: AndroidRunnerElementTargetPayload?
    let point: AndroidRunnerNormalizedPointPayload?
    let endPoint: AndroidRunnerNormalizedPointPayload?
    let durationMilliseconds: UInt64?
    let holdDurationMilliseconds: UInt64?
    let key: String?
    let text: String?
}

struct AndroidRunnerActionResolutionPayload: Codable, Sendable, Hashable {
    let method: String
    let target: AndroidRunnerElementTargetPayload?
    let point: AndroidRunnerNormalizedPointPayload?
    let endPoint: AndroidRunnerNormalizedPointPayload?
    let frameInScreenPoints: AndroidRunnerScreenRectPayload?
    let geometry: AndroidRunnerScreenGeometryPayload?
}

struct AndroidRunnerActionPerformedPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let actionID: String
    let scope: String
    let kind: String
    let resolution: AndroidRunnerActionResolutionPayload?
    let resolutionNanoseconds: UInt64
    let dispatchNanoseconds: UInt64
    /// Every finger the Runner put on the screen; absent from a Runner older than the field.
    let touches: [AndroidRunnerPerformedTouchPayload]?
}

struct AndroidRunnerPerformedTouchPayload: Codable, Sendable, Hashable {
    struct Point: Codable, Sendable, Hashable {
        let x: Double
        let y: Double
        let ms: UInt64
    }

    let kind: String
    let points: [Point]
    let durationMilliseconds: UInt64
    let startMilliseconds: UInt64
}

struct AndroidRunnerPointerRequestPayload: Codable, Sendable, Hashable {
    let gestureID: String
    let sequence: UInt64
    let phase: String
    let point: AndroidRunnerNormalizedPointPayload
}

struct AndroidRunnerPointerPerformedPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let gestureID: String
    let sequence: UInt64
    let phase: String
}

/// A Runner may report only bounded, request-scoped semantic failures. Transport, fencing and
/// malformed-wire failures remain host-owned protocol errors rather than guest-controlled codes.
struct AndroidRunnerErrorPayload: Codable, Sendable, Hashable {
    let runnerInstanceID: String
    let code: String
    let message: String
    /// The Runner says this request can succeed if asked again (a capture whose window tree
    /// changed under the read); absent leaves it to the code.
    var retryable: Bool?
}

private struct AndroidRunnerEnvelopeHeader: Decodable, Sendable {
    let version: ProtocolVersion
    let type: String
    let requestID: String?
}

private enum AndroidRunnerRemoteErrorCode: String, Sendable {
    case invalidArgument = "invalid_argument"
    case applicationNotForeground = "application_not_foreground"
    case applicationContextChanged = "application_context_changed"
    case capabilityUnavailable = "capability_unavailable"
    case targetNotFound = "target_not_found"
    case targetAmbiguous = "target_ambiguous"
    case targetNotActionable = "target_not_actionable"
    case inputUnsupported = "input_unsupported"
    case systemOverlayPresent = "system_overlay_present"
    case timeout

    var trailErrorCode: TrailErrorCode {
        switch self {
        case .invalidArgument: .invalidArgument
        case .applicationNotForeground: .applicationNotForeground
        case .applicationContextChanged: .applicationContextChanged
        case .capabilityUnavailable: .capabilityUnavailable
        case .targetNotFound: .targetNotFound
        case .targetAmbiguous: .targetAmbiguous
        case .targetNotActionable: .targetNotActionable
        case .inputUnsupported: .inputUnsupported
        case .systemOverlayPresent: .systemOverlayPresent
        case .timeout: .timeout
        }
    }

    var retryable: Bool {
        switch self {
        case .applicationNotForeground, .timeout: true
        case .invalidArgument, .applicationContextChanged, .capabilityUnavailable,
             .targetNotFound, .targetAmbiguous,
             .targetNotActionable, .inputUnsupported, .systemOverlayPresent: false
        }
    }
}

/// Runner-private projection of the already-grounded platform action. Public action summaries
/// intentionally retain the user's semantic query; native targets never leak back into them.
private struct AndroidRunnerPlatformActionSummary: Sendable {
    let scope: InputScope
    let kind: InputActionKind
    let applicationID: String?
    let target: ElementTarget?
    let point: NormalizedPoint?
    let endPoint: NormalizedPoint?
    let durationMilliseconds: UInt64?
    let holdDurationMilliseconds: UInt64?
    let key: InputKey?
    let text: String?

    init(_ action: PlatformInputAction) {
        switch action {
        case let .physical(action):
            scope = .physical
            applicationID = nil
            target = nil
            switch action {
            case let .tap(value):
                kind = .tap
                point = value
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case let .doubleTap(value):
                kind = .doubleTap
                point = value
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case let .longPress(value, duration):
                kind = .longPress
                point = value
                endPoint = nil
                durationMilliseconds = duration.milliseconds
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case let .swipe(start, end, duration):
                kind = .swipe
                point = start
                endPoint = end
                durationMilliseconds = duration.milliseconds
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case let .drag(start, end, holdDuration, moveDuration):
                kind = .drag
                point = start
                endPoint = end
                durationMilliseconds = moveDuration.milliseconds
                holdDurationMilliseconds = holdDuration.milliseconds
                key = nil
                text = nil
            case let .typeFocused(value):
                kind = .type
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = value
            case let .pressKey(value, _):
                // The Runner's key injection carries no meta state: both Android connections send a
                // key with modifiers below it (Emulator chord, scrcpy meta state) and never here.
                kind = .pressKey
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = value
                text = nil
            case .home:
                kind = .home
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case .back:
                kind = .back
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case .appSwitcher:
                kind = .appSwitcher
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case .shake:
                kind = .shake
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            case let .pressButton(_, hold):
                kind = .pressButton
                point = nil
                endPoint = nil
                durationMilliseconds = nil
                holdDurationMilliseconds = hold.milliseconds
                key = nil
                text = nil
            case .multiTouch:
                // Several fingers never reach the Runner: the Emulator's `sendTouch` and scrcpy
                // inject them below the guest. The Runner refuses the kind by name if one ever does.
                let summary = InputAction.physical(action).summary
                kind = summary.kind
                point = summary.point
                endPoint = summary.endPoint
                durationMilliseconds = summary.durationMilliseconds
                holdDurationMilliseconds = nil
                key = nil
                text = nil
            }
        case let .element(action):
            scope = .element
            point = nil
            endPoint = nil
            holdDurationMilliseconds = nil
            key = nil
            switch action {
            case let .tap(applicationID, target):
                kind = .tap
                self.applicationID = applicationID
                self.target = target
                durationMilliseconds = nil
                text = nil
            case let .doubleTap(applicationID, target):
                kind = .doubleTap
                self.applicationID = applicationID
                self.target = target
                durationMilliseconds = nil
                text = nil
            case let .longPress(applicationID, target, duration):
                kind = .longPress
                self.applicationID = applicationID
                self.target = target
                durationMilliseconds = duration.milliseconds
                text = nil
            case let .type(applicationID, target, value):
                kind = .type
                self.applicationID = applicationID
                self.target = target
                durationMilliseconds = nil
                text = value
            case let .fill(applicationID, target, value):
                kind = .fill
                self.applicationID = applicationID
                self.target = target
                durationMilliseconds = nil
                text = value
            }
        }
    }
}

struct AndroidRunnerEnvelope<Payload: Codable & Sendable>: Codable, Sendable {
    let version: ProtocolVersion
    let type: String
    let requestID: String?
    let payload: Payload
}

package struct AndroidRunnerHandshakeExpectation: Sendable, Hashable {
    static let product = "app.vivaz.trail.runner"
    /// The Runner APK's own platform claim (`runner-protocol.yaml` `identity.platform`). One APK
    /// serves the emulator and physical devices, so this names the Runner build, not the device
    /// kind; which device the generation is for travels in the token's `deviceID`.
    static let platform = "android-emulator"
    /// The device namespaces a Runner generation may be for.
    static let deviceNamespaces: Set<DeviceNamespace> = [.androidEmulator, .androidDevice]

    let protocolVersion: ProtocolVersion
    let buildIdentity: String
    let artifactGeneration: String
    package let generationToken: GenerationToken
    let nonce: String

    var deviceID: DeviceID { generationToken.deviceID }
    var bootIdentity: String { generationToken.bootIdentity }

    package init(
        protocolVersion: ProtocolVersion = AndroidRunnerPrivateProtocol.version,
        buildIdentity: String,
        artifactGeneration: String,
        generationToken: GenerationToken,
        nonce: String,
    ) throws {
        guard protocolVersion == AndroidRunnerPrivateProtocol.version,
              Self.deviceNamespaces.contains(generationToken.deviceID.namespace),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(buildIdentity),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(artifactGeneration),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(generationToken.daemonBootID),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(generationToken.deviceID.rawValue),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(generationToken.bootIdentity),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(generationToken.sessionID),
              generationToken.ordinal > 0,
              generationToken.ordinal <= UInt64(Int64.max),
              AndroidRunnerPrivateProtocol.isBoundedIdentity(nonce)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android Runner handshake expectations are invalid or unsupported.",
            )
        }
        self.protocolVersion = protocolVersion
        self.buildIdentity = buildIdentity
        self.artifactGeneration = artifactGeneration
        self.generationToken = generationToken
        self.nonce = nonce
    }
}

struct AndroidValidatedRunnerHandshake: Sendable, Hashable {
    let runnerInstanceID: String
    let runnerChallenge: String
    let generationToken: GenerationToken
}

package enum AndroidRunnerPrivateProtocol {
    /// Independent from both the public daemon protocol and the iOS Runner protocol.
    static let version = ProtocolVersion(major: 0, minor: 2)
    static let maximumControlFrameSize = 1_048_576
    static let maximumPerceptionFrameSize = 8_388_608
    static let maximumToolFrameSize = 8_388_608
    static let maximumPerceptionAggregateTextBytes = 2 * 1024 * 1024
    static let maximumAccessibilityNodeCount = 3000
    static let maximumAccessibilityDepth = 60
    static let maximumAccessibilityTextBytesPerField = 16384
    static let maximumAccessibilityAggregateTextBytes = 2 * 1024 * 1024
    static let maximumClipboardUTF8Bytes = 4 * 1024 * 1024
    static let maximumInboundFrameSize = maximumPerceptionFrameSize
        + MemoryLayout<UInt32>.size
    static let maximumIdentityFieldBytes = 512
    static let maximumRequestIDBytes = 128
    static let minimumSecretBytes = 32
    static let authenticationByteCount = 32
    static let authenticationBase64ByteCount = 44
    /// Smallest Runner challenge: 16 random bytes in base64 (the Runner draws 32).
    static let minimumChallengeBase64Bytes = 24
    /// Domain separator of the host's proof in `runner.accepted`; never reused for another HMAC.
    static let acceptedProofDomain = "trail.android-runner.accepted.v1"
    private static let maximumRunnerErrorBytes = 16384

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    package static func makeSecret() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< minimumSecretBytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    package static func makeNonce() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0 ..< 32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
            .base64EncodedString()
    }

    static func authentication(
        for claims: AndroidRunnerHandshakeClaims,
        secret: Data,
    ) throws -> String {
        guard secret.count >= minimumSecretBytes else {
            throw AndroidRunnerPrivateProtocolError.invalidSecret
        }
        try validateIdentityBounds(claims)
        let canonicalClaims = try makeEncoder().encode(claims)
        let code = HMAC<SHA256>.authenticationCode(
            for: canonicalClaims,
            using: SymmetricKey(data: secret),
        )
        return Data(code).base64EncodedString()
    }

    static func encode(
        _ envelope: AndroidRunnerEnvelope<some Codable & Sendable>,
        maximumBodySize: Int = maximumControlFrameSize,
    ) throws -> Data {
        let body: Data
        do {
            body = try makeEncoder().encode(envelope)
        } catch {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard !body.isEmpty else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard isSupportedInboundBodySize(maximumBodySize),
              body.count <= maximumBodySize
        else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }
        return body
    }

    static func frame(
        body: Data,
        maximumBodySize: Int = maximumControlFrameSize,
    ) throws -> Data {
        guard !body.isEmpty else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard isSupportedInboundBodySize(maximumBodySize),
              body.count <= maximumBodySize,
              body.count <= Int(UInt32.max)
        else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }

        var length = UInt32(body.count).bigEndian
        var result = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        result.append(body)
        return result
    }

    /// Validates the fixed-width prefix before a caller allocates or reads a body buffer.
    /// The bound `decodeFrameLength` applies, for a body the reader already took off the socket.
    static func requireBodySize(_ count: Int, maximumBodySize: Int) throws {
        guard count > 0 else { throw AndroidRunnerPrivateProtocolError.malformedFrame }
        guard isSupportedInboundBodySize(maximumBodySize), count <= maximumBodySize else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }
    }

    static func decodeFrameLength(
        _ header: Data,
        maximumBodySize: Int = maximumControlFrameSize,
    ) throws -> Int {
        guard header.count == MemoryLayout<UInt32>.size else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        let length = header.withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).bigEndian
        }
        guard length > 0 else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard isSupportedInboundBodySize(maximumBodySize),
              Int(length) <= maximumBodySize
        else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }
        return Int(length)
    }

    static func validateHandshake(
        body: Data,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
    ) throws -> AndroidValidatedRunnerHandshake {
        let envelope: AndroidRunnerEnvelope<AndroidRunnerHandshakePayload> = try decode(body)
        try requireExactVersion(envelope.version, field: "envelope.version")
        guard envelope.type == AndroidRunnerMessageType.handshake else {
            throw AndroidRunnerPrivateProtocolError.unexpectedMessage(
                expected: AndroidRunnerMessageType.handshake,
                actual: envelope.type,
            )
        }
        guard envelope.requestID == nil else {
            throw AndroidRunnerPrivateProtocolError.requestMismatch
        }
        guard secret.count >= minimumSecretBytes else {
            throw AndroidRunnerPrivateProtocolError.invalidSecret
        }

        let claims = envelope.payload.claims
        try validateIdentityBounds(claims)
        guard envelope.payload.authentication.utf8.count == authenticationBase64ByteCount,
              let supplied = Data(base64Encoded: envelope.payload.authentication),
              supplied.count == authenticationByteCount
        else {
            throw AndroidRunnerPrivateProtocolError.authenticationFailed
        }
        let expected = try authenticationData(for: claims, secret: secret)
        guard constantTimeEqual(expected, supplied) else {
            throw AndroidRunnerPrivateProtocolError.authenticationFailed
        }

        guard claims.product == AndroidRunnerHandshakeExpectation.product else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "product")
        }
        guard claims.platform == AndroidRunnerHandshakeExpectation.platform else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "platform")
        }
        guard claims.protocolVersion == expectation.protocolVersion else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "protocolVersion")
        }
        guard claims.buildIdentity == expectation.buildIdentity else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "buildIdentity")
        }
        guard claims.artifactGeneration == expectation.artifactGeneration else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "artifactGeneration")
        }
        guard claims.daemonBootID == expectation.generationToken.daemonBootID else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "daemonBootID")
        }
        guard claims.deviceID == expectation.generationToken.deviceID.rawValue else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "deviceID")
        }
        guard claims.bootIdentity == expectation.generationToken.bootIdentity else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "bootIdentity")
        }
        guard claims.sessionID == expectation.generationToken.sessionID else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "sessionID")
        }
        guard claims.generationOrdinal == expectation.generationToken.ordinal else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "generationOrdinal")
        }
        guard claims.nonce == expectation.nonce else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "nonce")
        }
        return AndroidValidatedRunnerHandshake(
            runnerInstanceID: claims.runnerInstanceID,
            runnerChallenge: claims.runnerChallenge,
            generationToken: expectation.generationToken,
        )
    }

    /// `HMAC-SHA256(secret, domain || 0x00 || runnerChallenge || 0x00 || runnerInstanceID || 0x00 || nonce)`,
    /// each field as its UTF-8 bytes exactly as carried in the handshake claims, base64-encoded.
    /// The Runner draws `runnerChallenge` per connection, so the proof cannot be replayed.
    static func acceptedProof(
        runnerChallenge: String,
        runnerInstanceID: String,
        nonce: String,
        secret: Data,
    ) throws -> String {
        guard secret.count >= minimumSecretBytes else {
            throw AndroidRunnerPrivateProtocolError.invalidSecret
        }
        var message = Data()
        for (index, field) in [acceptedProofDomain, runnerChallenge, runnerInstanceID, nonce].enumerated() {
            if index > 0 { message.append(0) }
            message.append(contentsOf: field.utf8)
        }
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret))
        return Data(code).base64EncodedString()
    }

    static func acceptedBody(
        handshake: AndroidValidatedRunnerHandshake,
        expectation: AndroidRunnerHandshakeExpectation,
        secret: Data,
    ) throws -> Data {
        let proof = try acceptedProof(
            runnerChallenge: handshake.runnerChallenge,
            runnerInstanceID: handshake.runnerInstanceID,
            nonce: expectation.nonce,
            secret: secret,
        )
        return try encode(
            AndroidRunnerEnvelope(
                version: version,
                type: AndroidRunnerMessageType.accepted,
                requestID: nil,
                payload: AndroidRunnerAcceptedPayload(proof: proof),
            ),
        )
    }

    static func pingBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.ping,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func validatePong(
        body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws {
        try validateInstanceResponse(
            body: body,
            expectedType: AndroidRunnerMessageType.pong,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
    }

    /// The subscribe request of `push`.
    static func subscribeBody(_ push: AndroidRunnerPush, requestID: String) throws -> Data {
        try requestBody(
            type: push.subscription.request,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func validateSubscribed(
        _ push: AndroidRunnerPush,
        body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws {
        try validateInstanceResponse(
            body: body,
            expectedType: push.subscription.answer,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
    }

    /// The largest push frame; anything bigger is a response and is not decoded.
    static let maximumPushFrameSize = 1_024

    /// The Runner's unsolicited push `body` is, or nil for a response.
    static func push(in body: Data) -> AndroidRunnerPush? {
        guard body.count <= maximumPushFrameSize,
              let envelope = try? JSONDecoder().decode(AndroidRunnerPushProbe.self, from: body),
              envelope.requestID == nil
        else { return nil }
        return AndroidRunnerPush.allCases.first { $0.changedType == envelope.type }
    }

    /// Whether `body` is the Runner's unsolicited `runner.ui.changed` push, not a response.
    static func isUIChangedPush(_ body: Data) -> Bool {
        push(in: body) == .uiChanged
    }

    static func shutdownBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.shutdown,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func validateClosing(
        body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws {
        try validateInstanceResponse(
            body: body,
            expectedType: AndroidRunnerMessageType.closing,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
    }

    static func screenBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.screenGet,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func screenGeometry(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> ScreenGeometry {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerScreenPayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.screen,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return try geometry(from: envelope.payload.geometry)
    }

    static func perceptionBody(
        requestID: String,
        applicationID: String,
    ) throws -> Data {
        do {
            _ = try PerceptionRequest(applicationID: applicationID)
        } catch {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "applicationID")
        }
        return try requestBody(
            type: AndroidRunnerMessageType.perceptionSnapshot,
            requestID: requestID,
            payload: AndroidRunnerPerceptionRequestPayload(applicationID: applicationID),
        )
    }

    static func perceptionObservation(
        from body: Data,
        request: PerceptionRequest,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> PlatformPerceptionObservation {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerPerceptionSnapshotPayload> = try decode(
            body,
            maximumBodySize: maximumPerceptionFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.perceptionSnapshotResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )

        guard envelope.payload.applicationID == request.applicationID,
              !envelope.payload.nodes.isEmpty,
              envelope.payload.nodes.count <= PerceptionLimits.maximumNodes
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception")
        }
        try validateTruncation(
            truncated: envelope.payload.truncated,
            reason: envelope.payload.truncationReason,
        )
        try validatePerceptionPreorder(envelope.payload.nodes)
        try validatePerceptionAggregateTextBytes(
            nodes: envelope.payload.nodes,
            truncationReason: envelope.payload.truncationReason,
        )

        let nodes = try envelope.payload.nodes.enumerated().map { expectedIndex, payload in
            try perceptionNode(payload, expectedIndex: expectedIndex)
        }
        return try PlatformPerceptionObservation(
            applicationID: envelope.payload.applicationID,
            geometry: geometry(from: envelope.payload.geometry),
            nodes: nodes,
            truncated: envelope.payload.truncated,
            truncationReason: envelope.payload.truncationReason,
            keyboardVisible: envelope.payload.keyboardVisible,
        )
    }

    static func accessibilityTreeBody(
        requestID: String,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws -> Data {
        try validateAccessibilityRequestLimits(
            maximumNodeCount: maximumNodeCount,
            maximumDepth: maximumDepth,
        )
        return try requestBody(
            type: AndroidRunnerMessageType.accessibilityTree,
            requestID: requestID,
            payload: AndroidRunnerAccessibilityTreeRequestPayload(
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            ),
        )
    }

    static func accessibilityTreeSnapshot(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws -> AndroidRunnerAccessibilitySnapshot {
        try validateAccessibilityRequestLimits(
            maximumNodeCount: maximumNodeCount,
            maximumDepth: maximumDepth,
        )
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerAccessibilityTreePayload> = try decode(
            body,
            maximumBodySize: maximumToolFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.accessibilityTreeResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard !envelope.payload.nodes.isEmpty,
              envelope.payload.nodes.count <= maximumNodeCount
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "accessibility.nodes",
            )
        }
        try validateAccessibilityPreorder(
            envelope.payload.nodes,
            maximumDepth: maximumDepth,
        )
        try validateAccessibilityAggregateTextBytes(envelope.payload.nodes)
        let nodes = try envelope.payload.nodes.enumerated().map { index, payload in
            try accessibilityNode(
                from: payload,
                expectedIndex: index,
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            )
        }
        guard envelope.payload.truncationReason.map({ ["node_limit", "depth_limit"].contains($0) }) ?? true,
              envelope.payload.applicationID.map({ !$0.isEmpty && $0.utf8.count <= 255 }) ?? true
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "accessibility.tree")
        }
        return try AndroidRunnerAccessibilitySnapshot(
            geometry: geometry(from: envelope.payload.geometry),
            nodes: nodes,
            applicationID: envelope.payload.applicationID,
            truncationReason: envelope.payload.truncationReason,
        )
    }

    static func accessibilityHitTestBody(
        requestID: String,
        point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws -> Data {
        try validateAccessibilityRequestLimits(
            maximumNodeCount: maximumNodeCount,
            maximumDepth: maximumDepth,
        )
        return try requestBody(
            type: AndroidRunnerMessageType.accessibilityHitTest,
            requestID: requestID,
            payload: AndroidRunnerAccessibilityHitTestRequestPayload(
                x: point.x,
                y: point.y,
                maximumNodeCount: maximumNodeCount,
                maximumDepth: maximumDepth,
            ),
        )
    }

    static func accessibilityHitTestResult(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws -> AndroidRunnerAccessibilityHitTest {
        try validateAccessibilityRequestLimits(
            maximumNodeCount: maximumNodeCount,
            maximumDepth: maximumDepth,
        )
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerAccessibilityHitTestPayload> = try decode(
            body,
            maximumBodySize: maximumToolFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.accessibilityHitTestResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        if let node = envelope.payload.node {
            try validateAccessibilityAggregateTextBytes([node])
        }
        return try AndroidRunnerAccessibilityHitTest(
            geometry: geometry(from: envelope.payload.geometry),
            node: envelope.payload.node.map {
                try accessibilityNode(
                    from: $0,
                    expectedIndex: nil,
                    maximumNodeCount: maximumNodeCount,
                    maximumDepth: maximumDepth,
                )
            },
        )
    }

    static func clipboardReadBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.clipboardRead,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static let maximumRegionalLocales = 16

    static func regionalLocalesReadBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.regionalLocalesRead,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    /// Upper bounds on the supported lists: the device reports about 600 languages and 420 zones.
    static let maximumRegionalSupportedItems = 4_096

    static func regionalSupportedReadBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.regionalSupportedRead,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func regionalSupported(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> AndroidRunnerRegionalSupported {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerRegionalSupportedResultPayload> = try decode(
            body,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.regionalSupportedReadResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard envelope.payload.languages.count <= maximumRegionalSupportedItems,
              envelope.payload.languages.allSatisfy(isLocaleTag)
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "regional.supported.languages")
        }
        guard envelope.payload.timeZones.count <= maximumRegionalSupportedItems,
              envelope.payload.timeZones.allSatisfy({ (1...64).contains($0.utf8.count) })
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "regional.supported.timeZones")
        }
        return AndroidRunnerRegionalSupported(
            languages: envelope.payload.languages,
            timeZones: envelope.payload.timeZones,
        )
    }

    static func locationFusedMockSetBody(requestID: String, latitude: Double, longitude: Double) throws -> Data {
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "location.coordinate")
        }
        return try requestBody(
            type: AndroidRunnerMessageType.locationFusedMockSet,
            requestID: requestID,
            payload: AndroidRunnerFusedMockSetPayload(latitude: latitude, longitude: longitude),
        )
    }

    static func locationFusedMockClearBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.locationFusedMockClear,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static let fusedMockReasons: Set<String> = ["play_services_unavailable", "mock_mode_refused"]

    static func fusedMockResult(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedType: String,
    ) throws -> AndroidRunnerFusedMockResult {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerFusedMockResultPayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        if let reason = envelope.payload.reason, !fusedMockReasons.contains(reason) {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "location.reason")
        }
        return AndroidRunnerFusedMockResult(active: envelope.payload.active, reason: envelope.payload.reason)
    }

    /// Ten minutes of mono signed 16-bit PCM at 48 kHz.
    package static let maximumMicrophoneAudioBytes = 48_000 * 2 * 600
    /// Raw bytes of one audio chunk; in base64 it stays under the control frame limit.
    package static let maximumMicrophoneChunkBytes = 524_288
    static let microphoneReasons: Set<String> = ["app_not_found", "routing_refused"]

    static func microphoneSetBody(
        requestID: String,
        packageName: String,
        audioBytes: Int,
        loop: Bool,
        live: Bool = false,
    ) throws -> Data {
        guard isPackageName(packageName) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.packageName")
        }
        guard (0...maximumMicrophoneAudioBytes).contains(audioBytes), audioBytes.isMultiple(of: 2) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.audioBytes")
        }
        guard !live || (audioBytes == 0 && !loop) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.live")
        }
        return try requestBody(
            type: AndroidRunnerMessageType.microphoneSet,
            requestID: requestID,
            payload: AndroidRunnerMicrophoneSetPayload(
                packageName: packageName, audioBytes: audioBytes, loop: loop, live: live
            ),
        )
    }

    static func microphoneStreamBody(requestID: String, chunk: Data) throws -> Data {
        guard (2...maximumMicrophoneChunkBytes).contains(chunk.count), chunk.count.isMultiple(of: 2) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.stream")
        }
        return try requestBody(
            type: AndroidRunnerMessageType.microphoneStream,
            requestID: requestID,
            // No line breaks: the Runner decodes with NO_WRAP.
            payload: AndroidRunnerMicrophoneStreamPayload(audioBase64: chunk.base64EncodedString()),
        )
    }

    static func microphoneAudioBody(requestID: String, offset: Int, chunk: Data) throws -> Data {
        guard (2...maximumMicrophoneChunkBytes).contains(chunk.count), chunk.count.isMultiple(of: 2),
              offset >= 0, offset.isMultiple(of: 2), offset <= maximumMicrophoneAudioBytes - chunk.count
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.audio")
        }
        return try requestBody(
            type: AndroidRunnerMessageType.microphoneAudio,
            requestID: requestID,
            // No line breaks: the Runner decodes with NO_WRAP.
            payload: AndroidRunnerMicrophoneAudioPayload(offset: offset, audioBase64: chunk.base64EncodedString()),
        )
    }

    static func microphoneClearBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.microphoneClear,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func microphoneStateBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.microphoneState,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    /// The answer to a microphone set (`microphoneSetResult`) or clear (`microphoneClearResult`).
    static func microphoneResult(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedType: String,
    ) throws -> AndroidRunnerMicrophoneResult {
        let payload: AndroidRunnerMicrophoneResultPayload = try instanceResponse(
            body,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
            instance: \.runnerInstanceID,
        )
        if let reason = payload.reason, payload.active || !microphoneReasons.contains(reason) {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.reason")
        }
        return AndroidRunnerMicrophoneResult(active: payload.active, reason: payload.reason)
    }

    static func microphoneAudioAccepted(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedType: String = AndroidRunnerMessageType.microphoneAudioResult,
    ) throws -> Bool {
        let payload: AndroidRunnerMicrophoneAudioResultPayload = try instanceResponse(
            body,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
            instance: \.runnerInstanceID,
        )
        return payload.accepted
    }

    static func microphoneState(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> AndroidRunnerMicrophoneState {
        let payload: AndroidRunnerMicrophoneStatePayload = try instanceResponse(
            body,
            expectedType: AndroidRunnerMessageType.microphoneStateResult,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
            instance: \.runnerInstanceID,
        )
        guard payload.recordings >= 0, payload.active || !payload.recording else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "microphone.state")
        }
        return AndroidRunnerMicrophoneState(
            active: payload.active,
            recording: payload.recording,
            recordings: payload.recordings,
        )
    }

    /// A remote error, or the payload of a response of `expectedType` to `requestID` from this Runner.
    private static func instanceResponse<Payload: Codable & Sendable>(
        _ body: Data,
        expectedType: String,
        requestID: String,
        runnerInstanceID: String,
        instance: KeyPath<Payload, String>,
    ) throws -> Payload {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<Payload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: envelope.payload[keyPath: instance],
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return envelope.payload
    }

    /// The Runner's own package name rule: dot-separated Java identifiers, at least two segments.
    static func isPackageName(_ name: String) -> Bool {
        guard (1...255).contains(name.utf8.count) else { return false }
        let segments = name.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        return segments.allSatisfy { segment in
            guard let first = segment.utf8.first, isASCIILetter(first) else { return false }
            return segment.utf8.allSatisfy { isASCIILetter($0) || (0x30...0x39).contains($0) || $0 == 0x5F }
        }
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }

    static func regionalLocalesWriteBody(requestID: String, languages: [String]) throws -> Data {
        try validateLocaleTags(languages)
        return try requestBody(
            type: AndroidRunnerMessageType.regionalLocalesWrite,
            requestID: requestID,
            payload: AndroidRunnerRegionalLocalesPayload(languages: languages),
        )
    }

    static func regionalLocales(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedType: String,
    ) throws -> [String] {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerRegionalLocalesResultPayload> = try decode(
            body,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard envelope.payload.languages.count <= maximumRegionalLocales,
              envelope.payload.languages.allSatisfy(isLocaleTag)
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "regional.languages")
        }
        return envelope.payload.languages
    }

    private static func isLocaleTag(_ tag: String) -> Bool {
        guard (1...64).contains(tag.utf8.count) else { return false }
        return tag.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte)
                || (0x61...0x7A).contains(byte) || byte == 0x2D
        }
    }

    private static func validateLocaleTags(_ languages: [String]) throws {
        guard (1...maximumRegionalLocales).contains(languages.count),
              languages.allSatisfy(isLocaleTag)
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Locale list must hold 1 to 16 BCP 47 tags.",
            )
        }
    }

    static func clipboardSupportBody(requestID: String) throws -> Data {
        try requestBody(
            type: AndroidRunnerMessageType.clipboardSupport,
            requestID: requestID,
            payload: AndroidRunnerEmptyPayload(),
        )
    }

    static func clipboardToolsSupport(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> AndroidRunnerClipboardToolsSupport {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerClipboardSupportPayload> = try decode(
            body,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.clipboardSupportResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return AndroidRunnerClipboardToolsSupport(
            read: envelope.payload.read,
            write: envelope.payload.write,
        )
    }

    static func clipboardReadText(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws -> String {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerClipboardReadPayload> = try decode(
            body,
            maximumBodySize: maximumToolFrameSize,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.clipboardReadResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        return try decodeClipboardText(envelope.payload.textBase64)
    }

    static func clipboardWriteBody(requestID: String, text: String) throws -> Data {
        try validateRequestID(requestID)
        let byteCount = text.utf8.count
        guard byteCount <= maximumClipboardUTF8Bytes else {
            throw TrailError(
                code: .invalidArgument,
                message: "Clipboard text exceeds the 4 MiB UTF-8 limit.",
                details: [
                    .init(key: "maximumBytes", value: String(maximumClipboardUTF8Bytes)),
                    .init(key: "actualBytes", value: String(byteCount)),
                ],
            )
        }
        return try encode(
            AndroidRunnerEnvelope(
                version: version,
                type: AndroidRunnerMessageType.clipboardWrite,
                requestID: requestID,
                payload: AndroidRunnerClipboardWritePayload(
                    textBase64: Data(text.utf8).base64EncodedString(),
                ),
            ),
            maximumBodySize: maximumToolFrameSize,
        )
    }

    static func clipboardWriteByteCount(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedByteCount: Int,
    ) throws -> Int {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerClipboardWriteResultPayload> = try decode(
            body,
        )
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.clipboardWriteResult,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard expectedByteCount >= 0,
              expectedByteCount <= maximumClipboardUTF8Bytes,
              envelope.payload.byteCount == expectedByteCount
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "clipboard.byteCount",
            )
        }
        return envelope.payload.byteCount
    }

    static func actionBody(
        requestID: String,
        request: PlatformInputActionRequest,
    ) throws -> Data {
        if request.action == .physical(.shake) {
            throw TrailError(
                code: .inputUnsupported,
                message: "Android Shake is a host-fenced sensor action, not a Runner action.",
            )
        }
        if case let .physical(action) = request.action, case .pressButton = action {
            throw TrailError(
                code: .inputUnsupported,
                message: "Android hardware buttons are injected by the host, not the Runner.",
            )
        }
        let summary = AndroidRunnerPlatformActionSummary(request.action)
        return try requestBody(
            type: AndroidRunnerMessageType.actionPerform,
            requestID: requestID,
            payload: AndroidRunnerActionRequestPayload(
                actionID: request.actionID,
                scope: summary.scope.rawValue,
                kind: summary.kind.rawValue,
                applicationID: summary.applicationID,
                target: summary.target.map(targetPayload),
                point: summary.point.map(pointPayload),
                endPoint: summary.endPoint.map(pointPayload),
                durationMilliseconds: summary.durationMilliseconds,
                holdDurationMilliseconds: summary.holdDurationMilliseconds,
                key: summary.key?.rawValue,
                text: summary.text,
            ),
        )
    }

    static func actionResult(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedRequest: PlatformInputActionRequest,
    ) throws -> PlatformActionResult {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerActionPerformedPayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.actionPerformed,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )

        let summary = AndroidRunnerPlatformActionSummary(expectedRequest.action)
        guard envelope.payload.actionID == expectedRequest.actionID,
              envelope.payload.scope == summary.scope.rawValue,
              envelope.payload.kind == summary.kind.rawValue
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.response")
        }

        let resolution = try envelope.payload.resolution.map(actionResolution)
        try validateActionResolution(resolution, for: summary)
        return PlatformActionResult(
            resolution: resolution,
            resolutionNanoseconds: envelope.payload.resolutionNanoseconds,
            dispatchNanoseconds: envelope.payload.dispatchNanoseconds,
            touches: try (envelope.payload.touches ?? []).map(performedTouch),
        )
    }

    /// A touch the Runner reports, checked like every other field it sends: a known kind, one to
    /// three points inside the screen.
    static func performedTouch(_ payload: AndroidRunnerPerformedTouchPayload) throws -> PerformedTouch {
        guard let kind = ScreenTouchKind(rawValue: payload.kind),
              (1 ... 3).contains(payload.points.count),
              payload.points.allSatisfy({
                  $0.x.isFinite && $0.y.isFinite && (0 ... 1).contains($0.x) && (0 ... 1).contains($0.y)
              })
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.touches")
        }
        return PerformedTouch(
            kind: kind,
            points: payload.points.map { PerformedTouch.Point(x: $0.x, y: $0.y, ms: $0.ms) },
            durationMilliseconds: payload.durationMilliseconds,
            startMilliseconds: payload.startMilliseconds
        )
    }

    static func interactivePointerBody(
        requestID: String,
        event: InteractivePointerEvent,
    ) throws -> Data {
        guard event.gestureID.utf8.count <= 256 else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android Runner pointer gesture ID exceeds its private protocol limit.",
            )
        }
        guard event.sequence <= UInt64(Int64.max) else {
            throw TrailError(
                code: .invalidArgument,
                message: "The Android Runner pointer sequence exceeds its private protocol limit.",
            )
        }
        return try requestBody(
            type: AndroidRunnerMessageType.pointerPerform,
            requestID: requestID,
            payload: AndroidRunnerPointerRequestPayload(
                gestureID: event.gestureID,
                sequence: event.sequence,
                phase: event.phase.rawValue,
                point: pointPayload(event.point),
            ),
        )
    }

    static func validateInteractivePointerResult(
        from body: Data,
        requestID: String,
        runnerInstanceID: String,
        expectedEvent: InteractivePointerEvent,
    ) throws {
        try throwRemoteErrorIfPresent(
            body: body,
            requestID: requestID,
            runnerInstanceID: runnerInstanceID,
        )
        let envelope: AndroidRunnerEnvelope<AndroidRunnerPointerPerformedPayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.pointerPerformed,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard envelope.payload.gestureID == expectedEvent.gestureID,
              envelope.payload.sequence == expectedEvent.sequence,
              envelope.payload.phase == expectedEvent.phase.rawValue
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "pointer.response")
        }
    }

    static func isBoundedIdentity(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maximumIdentityFieldBytes
    }

    private static func decode<Payload: Codable & Sendable>(
        _ body: Data,
        maximumBodySize: Int = maximumControlFrameSize,
    ) throws -> AndroidRunnerEnvelope<Payload> {
        guard !body.isEmpty else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard isSupportedInboundBodySize(maximumBodySize),
              body.count <= maximumBodySize
        else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }
        do {
            return try JSONDecoder().decode(AndroidRunnerEnvelope<Payload>.self, from: body)
        } catch {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
    }

    private static func requestBody(
        type: String,
        requestID: String,
        payload: some Codable & Sendable,
    ) throws -> Data {
        try validateRequestID(requestID)
        return try encode(
            AndroidRunnerEnvelope(
                version: version,
                type: type,
                requestID: requestID,
                payload: payload,
            ),
        )
    }

    private static func validateInstanceResponse(
        body: Data,
        expectedType: String,
        requestID: String,
        runnerInstanceID: String,
    ) throws {
        try validateRequestID(requestID)
        guard isBoundedIdentity(runnerInstanceID) else {
            throw AndroidRunnerPrivateProtocolError.runnerInstanceMismatch
        }
        let envelope: AndroidRunnerEnvelope<AndroidRunnerInstancePayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: expectedType,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
    }

    private static func validateResponseEnvelope(
        _ envelope: AndroidRunnerEnvelope<some Codable & Sendable>,
        expectedType: String,
        requestID: String,
        runnerInstanceID: String,
        expectedRunnerInstanceID: String,
    ) throws {
        try requireExactVersion(envelope.version, field: "envelope.version")
        guard envelope.type == expectedType else {
            throw AndroidRunnerPrivateProtocolError.unexpectedMessage(
                expected: expectedType,
                actual: envelope.type,
            )
        }
        try validateRequestID(requestID)
        guard envelope.requestID == requestID else {
            throw AndroidRunnerPrivateProtocolError.requestMismatch
        }
        guard isBoundedIdentity(runnerInstanceID),
              runnerInstanceID == expectedRunnerInstanceID
        else {
            throw AndroidRunnerPrivateProtocolError.runnerInstanceMismatch
        }
    }

    private static func throwRemoteErrorIfPresent(
        body: Data,
        requestID: String,
        runnerInstanceID: String,
    ) throws {
        guard !body.isEmpty,
              body.count <= maximumPerceptionFrameSize
        else {
            throw AndroidRunnerPrivateProtocolError.frameTooLarge
        }
        let header: AndroidRunnerEnvelopeHeader
        do {
            header = try JSONDecoder().decode(AndroidRunnerEnvelopeHeader.self, from: body)
        } catch {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard header.type == AndroidRunnerMessageType.error else { return }

        let envelope: AndroidRunnerEnvelope<AndroidRunnerErrorPayload> = try decode(body)
        try validateResponseEnvelope(
            envelope,
            expectedType: AndroidRunnerMessageType.error,
            requestID: requestID,
            runnerInstanceID: envelope.payload.runnerInstanceID,
            expectedRunnerInstanceID: runnerInstanceID,
        )
        guard !envelope.payload.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              envelope.payload.message.utf8.count <= maximumRunnerErrorBytes
        else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
        guard let code = AndroidRunnerRemoteErrorCode(rawValue: envelope.payload.code) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "runner.error.code")
        }
        throw TrailError(
            code: code.trailErrorCode,
            message: envelope.payload.message,
            retryable: code.retryable || envelope.payload.retryable == true,
            details: [.init(key: "origin", value: "authenticated-android-runner")],
        )
    }

    private static func geometry(
        from payload: AndroidRunnerScreenGeometryPayload,
    ) throws -> ScreenGeometry {
        let viewport = try rect(from: payload.viewportInScreenPoints)
        let pixelSize: ScreenPixelSize?
        if let rawPixelSize = payload.pixelSize {
            do {
                pixelSize = try ScreenPixelSize(
                    width: rawPixelSize.width,
                    height: rawPixelSize.height,
                )
            } catch {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.pixelSize")
            }
        } else {
            pixelSize = nil
        }
        guard let declaredOrientation = ScreenOrientation(rawValue: payload.orientation) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.orientation")
        }
        let physicalOrientation: DevicePhysicalOrientation?
        if let rawPhysicalOrientation = payload.devicePhysicalOrientation {
            guard let parsed = DevicePhysicalOrientation(rawValue: rawPhysicalOrientation) else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "geometry.devicePhysicalOrientation",
                )
            }
            physicalOrientation = parsed
        } else {
            physicalOrientation = nil
        }
        let display: ScreenDisplay?
        if let surfaceRotation = payload.surfaceRotation {
            guard let pixelSize else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.pixelSize")
            }
            do {
                display = try AndroidSingleDisplay.display(upright: pixelSize, surfaceRotation: surfaceRotation)
            } catch {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.surfaceRotation")
            }
        } else {
            display = nil
        }
        let cornerRadii: ScreenCornerRadii?
        if let raw = payload.cornerRadii {
            do {
                cornerRadii = try ScreenCornerRadii(
                    topLeft: raw.topLeft,
                    topRight: raw.topRight,
                    bottomRight: raw.bottomRight,
                    bottomLeft: raw.bottomLeft,
                )
            } catch {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.cornerRadii")
            }
        } else {
            cornerRadii = nil
        }
        let geometry: ScreenGeometry
        do {
            geometry = try ScreenGeometry(
                viewportInScreenPoints: viewport,
                pixelSize: pixelSize,
                scale: payload.scale,
                devicePhysicalOrientation: physicalOrientation,
                display: display,
                cornerRadii: cornerRadii,
            )
        } catch {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry")
        }
        guard geometry.orientation == declaredOrientation else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.orientation")
        }
        return geometry
    }

    private static func rect(
        from payload: AndroidRunnerScreenRectPayload,
    ) throws -> ScreenRect {
        do {
            return try ScreenRect(
                x: payload.x,
                y: payload.y,
                width: payload.width,
                height: payload.height,
            )
        } catch {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "geometry.rect")
        }
    }

    private static func targetPayload(
        _ target: ElementTarget,
    ) throws -> AndroidRunnerElementTargetPayload {
        guard target.accessibilityIdentifier != nil || target.label != nil
            || target.title != nil || target.text != nil || target.role != nil
        else {
            throw TrailError(
                code: .invalidArgument,
                message: "Android Runner input requires a grounded semantic element target.",
            )
        }
        return AndroidRunnerElementTargetPayload(
            accessibilityIdentifier: target.accessibilityIdentifier,
            label: target.label,
            title: target.title,
            text: target.text,
            role: target.role?.rawValue,
            ordinal: target.ordinal,
        )
    }

    private static func pointPayload(
        _ point: NormalizedPoint,
    ) -> AndroidRunnerNormalizedPointPayload {
        AndroidRunnerNormalizedPointPayload(x: point.x, y: point.y)
    }

    private static func actionResolution(
        _ payload: AndroidRunnerActionResolutionPayload,
    ) throws -> InputResolution {
        guard let method = InputResolutionMethod(rawValue: payload.method) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.resolution.method")
        }
        return try InputResolution(
            method: method,
            target: payload.target.map(elementTarget),
            point: payload.point.map(normalizedPoint),
            endPoint: payload.endPoint.map(normalizedPoint),
            frameInScreenPoints: payload.frameInScreenPoints.map { try rect(from: $0) },
            geometry: payload.geometry.map(geometry),
        )
    }

    private static func elementTarget(
        _ payload: AndroidRunnerElementTargetPayload,
    ) throws -> ElementTarget {
        let role: PerceptionRole?
        if let rawRole = payload.role {
            guard let parsed = PerceptionRole(rawValue: rawRole) else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.target.role")
            }
            role = parsed
        } else {
            role = nil
        }
        do {
            return try ElementTarget(
                accessibilityIdentifier: payload.accessibilityIdentifier,
                label: payload.label,
                title: payload.title,
                text: payload.text,
                role: role,
                ordinal: payload.ordinal,
            )
        } catch {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.target")
        }
    }

    private static func normalizedPoint(
        _ payload: AndroidRunnerNormalizedPointPayload,
    ) throws -> NormalizedPoint {
        do {
            return try NormalizedPoint(x: payload.x, y: payload.y)
        } catch {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.point")
        }
    }

    private static func validateActionResolution(
        _ resolution: InputResolution?,
        for summary: AndroidRunnerPlatformActionSummary,
    ) throws {
        switch (summary.scope, summary.kind) {
        case (.physical, .tap), (.physical, .doubleTap), (.physical, .longPress):
            guard let resolution,
                  resolution.method == .explicitPoint,
                  resolution.point == summary.point,
                  resolution.endPoint == nil,
                  resolution.geometry != nil,
                  resolution.target == nil,
                  resolution.frameInScreenPoints == nil
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.resolution")
            }
        case (.physical, .swipe), (.physical, .drag):
            guard let resolution,
                  resolution.method == .explicitPoint,
                  resolution.point == summary.point,
                  resolution.endPoint == summary.endPoint,
                  resolution.geometry != nil,
                  resolution.target == nil,
                  resolution.frameInScreenPoints == nil
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.resolution")
            }
        case (.physical, .type), (.physical, .pressKey), (.physical, .home),
             (.physical, .back), (.physical, .appSwitcher):
            guard resolution == nil else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.resolution")
            }
        case (.element, .tap), (.element, .doubleTap), (.element, .longPress),
             (.element, .type), (.element, .fill):
            let expectedTarget = try summary.target.map { target in
                try elementTarget(targetPayload(target))
            }
            guard let resolution,
                  resolution.method == .nativeElement,
                  resolution.target == expectedTarget,
                  resolution.frameInScreenPoints != nil,
                  resolution.point == nil,
                  resolution.endPoint == nil,
                  resolution.geometry == nil
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.resolution")
            }
        default:
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "action.kind")
        }
    }

    private static func perceptionNode(
        _ payload: AndroidRunnerPerceptionNodePayload,
        expectedIndex: Int,
    ) throws -> PlatformPerceptionNode {
        guard payload.index == expectedIndex else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.index")
        }
        if expectedIndex == 0 {
            guard payload.parentIndex == nil else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.parentIndex")
            }
        } else {
            guard let parentIndex = payload.parentIndex,
                  parentIndex >= 0,
                  parentIndex < expectedIndex
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.parentIndex")
            }
        }
        guard let role = PerceptionRole(rawValue: payload.role) else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.role")
        }
        try validatePerceptionText(
            payload.platformRole,
            field: "perception.platformRole",
            requiresContent: true,
            maximumBytes: PerceptionLimits.maximumPlatformRoleBytes,
        )
        for text in [
            payload.accessibilityIdentifier,
            payload.label,
            payload.title,
            payload.value,
            payload.placeholder,
        ] {
            guard let text else { continue }
            try validatePerceptionText(
                text,
                field: "perception.text",
                requiresContent: false,
                maximumBytes: PerceptionLimits.maximumTextBytes,
            )
        }
        guard payload.checked == nil || payload.checkable == true else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.checked")
        }
        guard (payload.canScrollForward == nil && payload.canScrollBackward == nil)
            || payload.scrollable == true
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.canScroll")
        }
        if let systemOwner = payload.systemOwner {
            guard role == .window else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.systemOwner")
            }
            try validatePerceptionText(
                systemOwner,
                field: "perception.systemOwner",
                requiresContent: true,
                maximumBytes: PerceptionLimits.maximumApplicationIDBytes,
            )
        }
        return try PlatformPerceptionNode(
            index: payload.index,
            parentIndex: payload.parentIndex,
            role: role,
            platformRole: payload.platformRole,
            accessibilityIdentifier: payload.accessibilityIdentifier,
            label: payload.label,
            title: payload.title,
            value: payload.value,
            placeholder: payload.placeholder,
            frameInScreenPoints: rect(from: payload.frameInScreenPoints),
            enabled: payload.enabled,
            focused: payload.focused,
            selected: payload.selected,
            heading: payload.heading,
            checkable: payload.checkable,
            checked: payload.checked,
            systemOwner: payload.systemOwner,
            scrollable: payload.scrollable,
            canScrollForward: payload.canScrollForward,
            canScrollBackward: payload.canScrollBackward,
        )
    }

    private static func validatePerceptionPreorder(
        _ nodes: [AndroidRunnerPerceptionNodePayload],
    ) throws {
        var openPath: [Int] = []
        openPath.reserveCapacity(nodes.count)

        for (expectedIndex, node) in nodes.enumerated() {
            guard node.index == expectedIndex else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: "perception.index")
            }
            if expectedIndex == 0 {
                guard node.parentIndex == nil else {
                    throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                        field: "perception.parentIndex",
                    )
                }
                openPath.append(expectedIndex)
                continue
            }
            guard let parentIndex = node.parentIndex,
                  parentIndex >= 0,
                  parentIndex < expectedIndex,
                  let parentDepth = openPath.lastIndex(of: parentIndex)
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "perception.preorder",
                )
            }
            openPath.removeSubrange((parentDepth + 1)...)
            openPath.append(expectedIndex)
        }
    }

    private static func validateTruncation(
        truncated: Bool,
        reason: String?,
    ) throws {
        if truncated {
            guard let reason else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "perception.truncationReason",
                )
            }
            try validatePerceptionText(
                reason,
                field: "perception.truncationReason",
                requiresContent: true,
                maximumBytes: PerceptionLimits.maximumTextBytes,
            )
        } else if reason != nil {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "perception.truncationReason",
            )
        }
    }

    /// Bounds all guest-controlled descriptive text together, after each individual field
    /// has its own canonical limit. This prevents a valid-looking 10k-node tree from
    /// consuming unbounded memory or work through many small fields.
    private static func validatePerceptionAggregateTextBytes(
        nodes: [AndroidRunnerPerceptionNodePayload],
        truncationReason: String?,
    ) throws {
        var remaining = maximumPerceptionAggregateTextBytes

        func debit(_ value: String?) throws {
            guard let value else { return }
            let byteCount = value.utf8.count
            guard byteCount <= remaining else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "perception.aggregateTextBytes",
                )
            }
            remaining -= byteCount
        }

        try debit(truncationReason)
        for node in nodes {
            try debit(node.platformRole)
            try debit(node.accessibilityIdentifier)
            try debit(node.label)
            try debit(node.title)
            try debit(node.value)
            try debit(node.placeholder)
        }
    }

    private static func validateAccessibilityRequestLimits(
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws {
        guard maximumNodeCount == maximumAccessibilityNodeCount,
              maximumDepth == maximumAccessibilityDepth
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "accessibility.limits",
            )
        }
    }

    private static func validateAccessibilityPreorder(
        _ nodes: [AndroidRunnerAccessibilityNodePayload],
        maximumDepth: Int,
    ) throws {
        var ancestorAtDepth: [Int] = []
        ancestorAtDepth.reserveCapacity(min(maximumDepth + 1, nodes.count))

        for (expectedIndex, node) in nodes.enumerated() {
            guard node.index == expectedIndex,
                  node.depth >= 0,
                  node.depth <= maximumDepth
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "accessibility.preorder",
                )
            }

            if node.depth == 0 {
                guard node.parentIndex == nil else {
                    throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                        field: "accessibility.parentIndex",
                    )
                }
                ancestorAtDepth = [node.index]
                continue
            }

            guard node.depth <= ancestorAtDepth.count,
                  let parentIndex = node.parentIndex,
                  parentIndex == ancestorAtDepth[node.depth - 1]
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "accessibility.preorder",
                )
            }
            ancestorAtDepth.removeSubrange(node.depth...)
            ancestorAtDepth.append(node.index)
        }
    }

    private static func validateAccessibilityAggregateTextBytes(
        _ nodes: [AndroidRunnerAccessibilityNodePayload],
    ) throws {
        var remaining = maximumAccessibilityAggregateTextBytes

        func debit(_ value: String?) throws {
            guard let value else { return }
            let byteCount = value.utf8.count
            guard byteCount <= maximumAccessibilityTextBytesPerField,
                  byteCount <= remaining
            else {
                throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                    field: "accessibility.textBytes",
                )
            }
            remaining -= byteCount
        }

        for node in nodes {
            try debit(node.role)
            try debit(node.subrole)
            try debit(node.label)
            try debit(node.identifier)
            try debit(node.value)
            try debit(node.help)
            try debit(node.placeholder)
            try debit(node.roleDescription)
            try debit(node.className)
            try debit(node.packageName)
        }
    }

    private static func accessibilityNode(
        from payload: AndroidRunnerAccessibilityNodePayload,
        expectedIndex: Int?,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) throws -> AndroidRunnerAccessibilityNode {
        guard payload.index >= 0,
              payload.index < maximumNodeCount,
              expectedIndex.map({ payload.index == $0 }) ?? true,
              payload.depth >= 0,
              payload.depth <= maximumDepth,
              payload.parentIndex.map({ $0 >= 0 && $0 < payload.index }) ?? true,
              (payload.depth == 0) == (payload.parentIndex == nil),
              !(payload.secure && payload.value != nil),
              payload.checked == nil || payload.checkable == true
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "accessibility.node",
            )
        }

        return try AndroidRunnerAccessibilityNode(
            index: payload.index,
            parentIndex: payload.parentIndex,
            depth: payload.depth,
            role: payload.role,
            subrole: payload.subrole,
            label: payload.label,
            identifier: payload.identifier,
            value: payload.value,
            help: payload.help,
            placeholder: payload.placeholder,
            roleDescription: payload.roleDescription,
            frameInScreenPoints: payload.frameInScreenPoints.map(rect),
            enabled: payload.enabled,
            focused: payload.focused,
            selected: payload.selected,
            traitsRaw: payload.traitsRaw,
            secure: payload.secure,
            heading: payload.heading,
            checkable: payload.checkable,
            checked: payload.checked,
            className: payload.className,
            packageName: payload.packageName,
        )
    }

    private static func decodeClipboardText(_ textBase64: String) throws -> String {
        let maximumBase64Bytes = ((maximumClipboardUTF8Bytes + 2) / 3) * 4
        guard textBase64.utf8.count <= maximumBase64Bytes,
              let data = Data(base64Encoded: textBase64),
              data.count <= maximumClipboardUTF8Bytes,
              data.base64EncodedString() == textBase64,
              let text = String(data: data, encoding: .utf8)
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(
                field: "clipboard.textBase64",
            )
        }
        return text
    }

    private static func validatePerceptionText(
        _ value: String,
        field: String,
        requiresContent: Bool,
        maximumBytes: Int,
    ) throws {
        guard value.utf8.count <= maximumBytes,
              !requiresContent || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: field)
        }
    }

    private static func isSupportedInboundBodySize(_ value: Int) -> Bool {
        value == maximumControlFrameSize || value == maximumPerceptionFrameSize
    }

    private static func validateIdentityBounds(_ claims: AndroidRunnerHandshakeClaims) throws {
        let values = [
            claims.product,
            claims.platform,
            claims.buildIdentity,
            claims.artifactGeneration,
            claims.daemonBootID,
            claims.deviceID,
            claims.bootIdentity,
            claims.sessionID,
            claims.runnerInstanceID,
            claims.nonce,
            claims.runnerChallenge,
        ]
        guard values.allSatisfy(isBoundedIdentity),
              claims.runnerChallenge.utf8.count >= minimumChallengeBase64Bytes,
              claims.generationOrdinal > 0,
              claims.generationOrdinal <= UInt64(Int64.max)
        else {
            throw AndroidRunnerPrivateProtocolError.malformedFrame
        }
    }

    private static func validateRequestID(_ requestID: String) throws {
        guard !requestID.isEmpty,
              requestID.utf8.count <= maximumRequestIDBytes
        else {
            throw AndroidRunnerPrivateProtocolError.requestMismatch
        }
    }

    private static func requireExactVersion(_ actual: ProtocolVersion, field: String) throws {
        guard actual == version else {
            throw AndroidRunnerPrivateProtocolError.fieldMismatch(field: field)
        }
    }

    private static func authenticationData(
        for claims: AndroidRunnerHandshakeClaims,
        secret: Data,
    ) throws -> Data {
        let canonicalClaims = try makeEncoder().encode(claims)
        return Data(
            HMAC<SHA256>.authenticationCode(
                for: canonicalClaims,
                using: SymmetricKey(data: secret),
            ),
        )
    }

    private static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8.zero) { difference, pair in
            difference | (pair.0 ^ pair.1)
        } == 0
    }
}

/// The Runner's unsolicited pushes. Each starts with its own subscribe and
/// carries no value: "read again".
package enum AndroidRunnerPush: String, Sendable, Hashable, CaseIterable {
    case uiChanged = "ui"
    case permissionsChanged = "permissions"
    case packagesChanged = "packages"
    case regionalChanged = "regional"
    case settingsChanged = "settings"
    case hingeChanged = "hinge"
    case locationChanged = "location"
    case screenReaderChanged = "screen-reader"
    case microphoneChanged = "microphone"

    /// The request that starts this push, and its answer.
    var subscription: (request: String, answer: String) {
        ("runner.\(rawValue).subscribe", "runner.\(rawValue).subscribed")
    }

    /// The type of the push itself.
    var changedType: String { "runner.\(rawValue).changed" }
}

/// Just enough of an envelope to tell the Runner's push from a response.
private struct AndroidRunnerPushProbe: Decodable {
    let type: String
    let requestID: String?
}
