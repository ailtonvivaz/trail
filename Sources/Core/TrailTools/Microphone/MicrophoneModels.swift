import Foundation
import TrailRuntime

public struct MicrophoneSelection: Codable, Equatable, Sendable {
    public let source: String
    public let applicationID: String?
    public let path: String?
    public let loop: Bool?
    public let text: String?
    public let voice: String?
    public let language: String?
    /// The Mac's input a host source plays, by its ID; nil follows the Mac's default input.
    public let input: String?

    /// The most characters speech plays.
    public static let speechLimit = 256

    public init(
        source: String,
        applicationID: String? = nil,
        path: String? = nil,
        loop: Bool? = nil,
        text: String? = nil,
        voice: String? = nil,
        language: String? = nil,
        input: String? = nil
    ) {
        self.source = source
        self.applicationID = applicationID
        self.path = path
        self.loop = loop
        self.text = text
        self.voice = voice
        self.language = language
        self.input = input
    }

    /// The same audio: what a preset or a recent entry stands for, whatever the app.
    public func sameAudio(as other: Self) -> Bool {
        source == other.source && path == other.path && (loop ?? false) == (other.loop ?? false)
            && text == other.text && voice == other.voice && language == other.language
    }

    public func validatedForPreset() throws -> Self {
        guard source == "file" || source == "speech" else {
            throw invalid("source", "Only files and speech can be saved as microphone presets.")
        }
        guard applicationID != nil else {
            throw invalid("applicationId", "Choose an app for this microphone preset.")
        }
        try validateFields()
        return self
    }

    public func validated(for deviceID: DeviceID, previousApplicationID: String? = nil) throws -> Self {
        try validateFields()
        // A simulated input names the app under test: its recordings are the ones Trail reports.
        if deviceID.namespace == .iOSSimulator || deviceID.namespace == .androidEmulator,
           applicationID == nil, source != "off" {
            guard source == "silence", let previousApplicationID else {
                throw invalid("applicationId", "Choose an app to track its microphone activity.")
            }
            return Self(source: source, applicationID: previousApplicationID)
        }
        return self
    }

    public static func validateApplicationID(_ id: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard !id.isEmpty, id.utf8.count <= 255,
              id.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            throw TrailError(
                code: .invalidArgument, message: "Enter a valid application ID.",
                details: [.init(key: "field", value: "applicationId")]
            )
        }
    }

    private func validateFields() throws {
        if let applicationID { try Self.validateApplicationID(applicationID) }
        guard source == "file" || (path == nil && loop == nil) else {
            throw invalid("path", "Only a file source accepts a path or loop option.")
        }
        guard source == "speech" || (text == nil && voice == nil && language == nil) else {
            throw invalid("text", "Only a speech source accepts text, a voice or a language.")
        }
        guard source == "host" || input == nil else {
            throw invalid("input", "Only a host source accepts an input.")
        }
        if let input, input.isEmpty || input.utf8.count > 256 || input.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            throw invalid("input", "Choose one of the Mac's inputs from get_microphone.")
        }
        switch source {
        case "file":
            guard let path, path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= 4096 else {
                throw invalid("path", "Provide an absolute path to an audio file on the host.")
            }
        case "speech":
            guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw invalid("text", "Enter the text to speak.")
            }
            guard text.count <= Self.speechLimit else {
                throw invalid("text", "Limit speech to \(Self.speechLimit) characters.")
            }
            for (field, value) in [("voice", voice), ("language", language)] {
                if let value, value.utf8.count > 256 || value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw invalid(field, "Enter a valid speech voice or language identifier.")
                }
            }
        case "silence", "host", "off":
            break
        default:
            throw invalid("source", "Choose silence, host, file or speech, or turn simulation off.")
        }
    }

    private func invalid(_ field: String, _ message: String) -> TrailError {
        TrailError(code: .invalidArgument, message: message, details: [.init(key: "field", value: field)])
    }
}

/// One of the Mac's audio inputs, as macOS names it.
public struct MicrophoneInput: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct MicrophoneState: Equatable, Sendable {
    public let deviceID: String
    public let supportedSources: [String]
    public let unsupportedReason: String?
    public let source: String
    public let applicationID: String?
    public let injecting: Bool
    public let pending: Bool
    public let permission: String
    public let history: [MicrophoneEvent]
    public let level: Double?
    /// The source the device plays, with its fields (text, file, input); nil when off.
    public let selection: MicrophoneSelection?
    /// Seconds of audio a file or speech source plays at each recording, its first silence included.
    public let audioDuration: Double?
    /// The Mac's inputs a host source can play, when the device offers it.
    public let inputs: [MicrophoneInput]
    /// The input the Mac uses by default, among `inputs`.
    public let defaultInput: String?

    public init(
        deviceID: String,
        supportedSources: [String],
        unsupportedReason: String? = nil,
        source: String,
        applicationID: String? = nil,
        injecting: Bool,
        pending: Bool,
        permission: String,
        history: [MicrophoneEvent],
        level: Double? = nil,
        selection: MicrophoneSelection? = nil,
        audioDuration: Double? = nil,
        inputs: [MicrophoneInput] = [],
        defaultInput: String? = nil
    ) {
        self.deviceID = deviceID
        self.supportedSources = supportedSources
        self.unsupportedReason = unsupportedReason
        self.source = source
        self.applicationID = applicationID
        self.injecting = injecting
        self.pending = pending
        self.permission = permission
        self.history = history
        self.level = level
        self.selection = selection
        self.audioDuration = audioDuration
        self.inputs = inputs
        self.defaultInput = defaultInput
    }

    public func requireSupport() throws {
        if let unsupportedReason {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Microphone simulation is unavailable on this device.",
                details: [.init(key: "reason", value: unsupportedReason)]
            )
        }
    }
}

public enum MicrophoneProviderEvent: Sendable {
    /// The audio a file or speech source plays at each recording is ready: its length in seconds.
    case prepared(duration: Double)
    case started
    case paused
    case resumed
    case level(Double)
    /// Native stream activity does not establish the duration of a recording.
    case finished(duration: Double?)
    /// The source stopped playing, and the provider still routes the device to it (silence).
    case failed
    /// Someone else chose the device's input: the provider gave the route back and holds nothing.
    case released
}

public protocol MicrophoneProvider: Sendable {
    /// The Mac's microphone authorization. These reads must never request microphone access.
    var permission: String { get }
    /// The authorization that applies to `deviceID`.
    func permission(for deviceID: DeviceID) -> String
    func supportedSources(for deviceID: DeviceID) -> [String]
    /// Why `deviceID` offers no source when the provider knows better than its kind of device
    /// (`driverRequired`: Trail Microphone is not installed); nil otherwise.
    func unsupportedReason(for deviceID: DeviceID) -> String?
    /// The Mac's inputs a host source can play, and the one macOS uses by default.
    var hostInputs: [MicrophoneInput] { get }
    var defaultHostInput: String? { get }
    /// Signals each change of `hostInputs` or `defaultHostInput` (an input plugged in or out).
    func hostInputChanges() -> AsyncStream<Void>
    /// Opens one of the Mac's inputs (nil: its default one) only to measure it; nil when the provider
    /// has none. Never asks for access: it throws when access was not granted.
    func monitorHostInput(
        _ input: String?,
        onLevel: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws -> (any HostMicrophoneRecording)?

    /// Replace the source only on success. Report events in capture order. A host
    /// selection can pause and resume within a recording and start a new recording
    /// after finishing. A failure ends the selection for every source.
    func set(
        _ selection: MicrophoneSelection,
        using access: DeviceSessionAccess,
        onEvent: @escaping @Sendable (MicrophoneProviderEvent) -> Void
    ) async throws

    /// Stop sending audio even if releasing the app fails. Preserve ownership on
    /// failure so a later stop can retry the release.
    func stop(deviceID: DeviceID) async throws

    /// Release obsolete resources after the device session itself has ended.
    func discard(deviceID: DeviceID) async
}

extension MicrophoneProvider {
    public func permission(for deviceID: DeviceID) -> String { permission }
    public func unsupportedReason(for deviceID: DeviceID) -> String? { nil }
    public var hostInputs: [MicrophoneInput] { [] }
    public var defaultHostInput: String? { nil }
    public func hostInputChanges() -> AsyncStream<Void> { AsyncStream { $0.finish() } }
    public func monitorHostInput(
        _ input: String?,
        onLevel: @escaping @Sendable (Double) -> Void,
        onFailure: @escaping @Sendable () -> Void
    ) throws -> (any HostMicrophoneRecording)? { nil }
    public func discard(deviceID: DeviceID) async {}
}
