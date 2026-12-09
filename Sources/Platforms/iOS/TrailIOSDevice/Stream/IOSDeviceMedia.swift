import Foundation
import TrailRuntime

/// One stream the iPhone's media server lists, with the client session it was started for.
public struct IOSDeviceMediaStream: Sendable, Hashable {
    /// Lowercase UUID of the client session that started the stream; `nil` when the server did not
    /// say (never ours).
    public let clientSessionID: String?
    public let remoteSSRC: UInt32?
    public let payloadType: Int?

    public init(clientSessionID: String?, remoteSSRC: UInt32? = nil, payloadType: Int? = nil) {
        self.clientSessionID = clientSessionID?.lowercased()
        self.remoteSSRC = remoteSSRC
        self.payloadType = payloadType
    }
}

/// What the iPhone's media server runs, read without starting or stopping anything.
public struct IOSDeviceMediaStatus: Sendable, Hashable {
    public let running: Bool
    /// Whether the answer listed its streams. `false`: a shape not seen, `streams` says nothing and
    /// `running` is all that is known.
    public let listed: Bool
    public let streams: [IOSDeviceMediaStream]

    public init(running: Bool, listed: Bool = true, streams: [IOSDeviceMediaStream]) {
        self.running = running
        self.listed = listed
        self.streams = streams
    }
}

/// Why a media call (status, open, stop, close) did not succeed.
public enum IOSDeviceMediaFailure: Error, Sendable, Hashable {
    /// The display service link dropped while the tunnel is alive (or the library did not prove the tunnel either way).
    /// The Session goes on.
    case unavailable(String)
    /// The generation's tunnel is gone (the library's `tunnel: "lost"`, or a closed generation): the Session is retired.
    case tunnelLost(String)
    /// The device answered with an error: nothing was started or stopped by that request.
    case refused(String)
    /// Other sessions' streams prevent stopping ours (`stopAll` would end theirs too).
    case kept(String)
    /// CoreMediaIO capture inside an app bundle requires macOS Camera permission first.
    case cameraPermissionRequired(String)
    /// macOS Camera permission was denied or restricted for this app bundle.
    case cameraPermissionDenied(String)
    case timeout(String)
    case other(String)

    public var message: String {
        switch self {
        case let .unavailable(message), let .tunnelLost(message), let .refused(message), let .kept(message),
             let .cameraPermissionRequired(message), let .cameraPermissionDenied(message),
             let .timeout(message), let .other(message):
            message
        }
    }
}

/// Visible size of the encoded picture in pixels, the SPS conformance window applied.
public struct IOSDevicePixelSize: Sendable, Hashable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

/// What an open stream pushes, on the generation's own thread, without being asked.
public enum IOSDeviceStreamEvent: Sendable, Hashable {
    /// The HEVC parameter sets (NAL units without length prefix): before the first access unit and
    /// whenever they change. `visiblePixels` is the picture size with the conformance window applied.
    case parameterSets(vps: Data, sps: Data, pps: Data, visiblePixels: IOSDevicePixelSize?)
    /// Pre-built decoder configuration record (`avcC` for H.264, `hvcC` for HEVC) from a zero-copy
    /// compressed stream such as CoreMediaIO on iOS 26.
    case codecConfiguration(codec: ScreenStreamCodec, data: Data, visiblePixels: IOSDevicePixelSize)
    /// One access unit as 4-byte length-prefixed NAL units (AVCC); `isSync` marks a keyframe.
    case accessUnit(Data, isSync: Bool, rtpTimestamp: UInt32)
    /// No datagram arrived for a while. The stream may recover; ask for a keyframe.
    case stalled(String)
    /// The tunnel closed or the receive failed: the stream is over.
    case ended(String)
    /// A best-effort step failed; for the debug log.
    case issue(String)
}

/// What the device answered when the stream opened.
public struct IOSDeviceStreamInfo: Sendable, Hashable {
    public let payloadType: Int?
    public let ssrc: UInt32?
    public let remoteSSRC: UInt32?

    public init(payloadType: Int?, ssrc: UInt32?, remoteSSRC: UInt32?) {
        self.payloadType = payloadType
        self.ssrc = ssrc
        self.remoteSSRC = remoteSSRC
    }
}

/// The one screen stream of a generation: video, plus the device's sound while a recording asks for it
/// (any media session also holds the iPhone microphone, so the video lives only while the mirror or a
/// recording is visible, and the sound only while a recording with sound runs).
public protocol IOSDeviceStream: Sendable {
    /// Asks the device for a keyframe; repeated requests are coalesced by the library.
    func requestKeyframe()
    /// Adds the device's sound to this stream's client session, without restarting the video. `events` is
    /// called from the generation's own thread until the sound's `close()` returns; it must not block.
    /// Throws `IOSDeviceMediaFailure` (`.refused`: the device answered with an error, nothing started).
    func openAudio(events: @escaping @Sendable (IOSDeviceAudioEvent) -> Void) async throws -> any IOSDeviceAudioStream
    /// Ends the receive path, then stops only this client session's streams on the device (the sound too,
    /// whose events end with `.ended`). No event is delivered after it returns. Throws `IOSDeviceMediaFailure`
    /// when the stop is not confirmed.
    func close() async throws
}

public extension IOSDeviceStream {
    /// A stream without device sound (CoreMediaIO on iOS 26 or earlier, test fakes).
    func openAudio(events: @escaping @Sendable (IOSDeviceAudioEvent) -> Void) async throws -> any IOSDeviceAudioStream {
        throw IOSDeviceMediaFailure.other("This screen stream carries no device sound.")
    }
}

/// What the sound stream pushes, on the generation's own thread.
public enum IOSDeviceAudioEvent: Sendable, Hashable {
    /// One raw AAC-ELD access unit. `hostNanoseconds` is the host uptime (`CLOCK_UPTIME_RAW`) of its first
    /// sample; `filled` marks silence put in place of packets that never arrived.
    case unit(Data, rtpTimestamp: UInt32, hostNanoseconds: UInt64, filled: Bool)
    /// No datagram arrived for a while; the stream may recover (the gap is filled with silence).
    case stalled(String)
    /// The tunnel closed, or the screen stream closed: no more units.
    case ended(String)
    /// A best-effort step failed; for the debug log.
    case issue(String)
}

/// The format of the device's sound, as the library assumes it: the negotiation does not name the codec.
public struct IOSDeviceAudioFormat: Sendable, Hashable {
    public let sampleRate: Int
    public let channels: Int
    public let framesPerPacket: Int
    /// AAC-ELD AudioSpecificConfig.
    public let audioSpecificConfig: Data
    /// The sound stream's name on the phone, when it gave one.
    public let remoteSSRC: UInt32?

    public init(sampleRate: Int, channels: Int, framesPerPacket: Int, audioSpecificConfig: Data, remoteSSRC: UInt32?) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.framesPerPacket = framesPerPacket
        self.audioSpecificConfig = audioSpecificConfig
        self.remoteSSRC = remoteSSRC
    }
}

/// The device's sound beside an open screen stream.
public protocol IOSDeviceAudioStream: Sendable {
    var format: IOSDeviceAudioFormat { get }
    /// Ends the receive path, then stops only the sound stream on the device (the video goes on). Idempotent;
    /// no event is delivered after it returns. Throws `IOSDeviceMediaFailure` when the stop is not confirmed.
    func close() async throws
}

/// The screen of the device as lockdown reports it: pixels (portrait) and the point scale. A value the
/// device did not give is `nil`.
public struct IOSDeviceDisplayInfo: Sendable, Hashable {
    public let widthPixels: Int?
    public let heightPixels: Int?
    public let scale: Double?
    /// Why a value is missing (a lockdown read failed or was not a number); for the debug log.
    public let issues: [String]

    public init(widthPixels: Int?, heightPixels: Int?, scale: Double?, issues: [String] = []) {
        self.widthPixels = widthPixels
        self.heightPixels = heightPixels
        self.scale = scale
        self.issues = issues
    }
}

/// Wire format of the library's media replies, decoded here so it is tested without the device.
extension IOSDeviceGenerationJSON {
    private struct MediaErrorBody: Decodable {
        let kind: String
        let message: String
        /// `"alive"` | `"lost"` when the library proved the tunnel after dropping a link; `lost` beats the kind.
        let tunnel: String?
    }

    private struct MediaStatusReply: Decodable {
        struct Stream: Decodable {
            let clientSessionId: String?
            let remoteSsrc: UInt32?
            let payloadType: Int?
        }

        struct Status: Decodable {
            let running: Bool
            let listed: Bool?
            let streams: [Stream]
        }

        let ok: Bool
        let status: Status?
        let error: MediaErrorBody?
    }

    private struct StreamOpenReply: Decodable {
        struct Info: Decodable {
            let payloadType: Int?
            let ssrc: UInt32?
            let remoteSsrc: UInt32?
        }

        let ok: Bool
        let info: Info?
        let error: MediaErrorBody?
    }

    private struct AudioOpenReply: Decodable {
        struct Info: Decodable {
            let remoteSsrc: UInt32?
            let sampleRate: Int
            let channels: Int
            let framesPerPacket: Int
            let audioSpecificConfig: String
        }

        let ok: Bool
        let info: Info?
        let error: MediaErrorBody?
    }

    private struct DisplayReply: Decodable {
        struct Values: Decodable {
            let ScreenWidth: Double?
            let ScreenHeight: Double?
            let ScreenScaleFactor: Double?
            let issues: [String]?
        }

        let ok: Bool
        let values: Values?
        let error: MediaErrorBody?
    }

    private struct MediaAckReply: Decodable {
        let ok: Bool
        let error: MediaErrorBody?
    }

    public static func decodeMediaStatus(_ data: Data) throws -> IOSDeviceMediaStatus {
        let reply: MediaStatusReply
        do {
            reply = try JSONDecoder().decode(MediaStatusReply.self, from: data)
        } catch {
            throw IOSDeviceMediaFailure.other("The media status reply could not be read.")
        }
        guard reply.ok, let status = reply.status else {
            throw mediaFailure(reply.error, fallback: "The media status reply carried no status.")
        }
        return IOSDeviceMediaStatus(
            running: status.running,
            listed: status.listed ?? true,
            streams: status.streams.map {
                IOSDeviceMediaStream(
                    clientSessionID: $0.clientSessionId,
                    remoteSSRC: $0.remoteSsrc,
                    payloadType: $0.payloadType
                )
            }
        )
    }

    public static func decodeStreamOpen(_ data: Data) throws -> IOSDeviceStreamInfo {
        let reply: StreamOpenReply
        do {
            reply = try JSONDecoder().decode(StreamOpenReply.self, from: data)
        } catch {
            throw IOSDeviceMediaFailure.other("The stream reply could not be read.")
        }
        guard reply.ok, let info = reply.info else {
            throw mediaFailure(reply.error, fallback: "The stream reply carried no information.")
        }
        return IOSDeviceStreamInfo(payloadType: info.payloadType, ssrc: info.ssrc, remoteSSRC: info.remoteSsrc)
    }

    public static func decodeAudioOpen(_ data: Data) throws -> IOSDeviceAudioFormat {
        let reply: AudioOpenReply
        do {
            reply = try JSONDecoder().decode(AudioOpenReply.self, from: data)
        } catch {
            throw IOSDeviceMediaFailure.other("The sound stream reply could not be read.")
        }
        guard reply.ok, let info = reply.info else {
            throw mediaFailure(reply.error, fallback: "The sound stream reply carried no information.")
        }
        guard let config = hexData(info.audioSpecificConfig), !config.isEmpty,
              info.sampleRate > 0, info.channels > 0, info.framesPerPacket > 0
        else {
            throw IOSDeviceMediaFailure.other("The sound stream reply carried an unusable format.")
        }
        return IOSDeviceAudioFormat(
            sampleRate: info.sampleRate,
            channels: info.channels,
            framesPerPacket: info.framesPerPacket,
            audioSpecificConfig: config,
            remoteSSRC: info.remoteSsrc
        )
    }

    /// The library's sound callback (kinds 1 unit, 2 stalled, 3 ended, 4 issue); `nil` for an unknown kind.
    public static func audioEvent(
        kind: Int32,
        data: Data,
        flags: UInt32,
        rtpTimestamp: UInt32,
        hostNanoseconds: UInt64
    ) -> IOSDeviceAudioEvent? {
        switch kind {
        case 1:
            return .unit(data, rtpTimestamp: rtpTimestamp, hostNanoseconds: hostNanoseconds, filled: flags & 1 != 0)
        case 2:
            return .stalled(String(decoding: data, as: UTF8.self))
        case 3:
            return .ended(String(decoding: data, as: UTF8.self))
        case 4:
            return .issue(String(decoding: data, as: UTF8.self))
        default:
            return nil
        }
    }

    /// Bytes of an even-length lowercase or uppercase hex string; `nil` otherwise.
    static func hexData(_ hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = hexValue(digits[index]), let low = hexValue(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    private static func hexValue(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a") ... UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A") ... UInt8(ascii: "F"): digit - UInt8(ascii: "A") + 10
        default: nil
        }
    }

    /// The screen size and scale from the lockdown reply; a missing key is `nil`, not an error.
    public static func decodeDisplay(_ data: Data) throws -> IOSDeviceDisplayInfo {
        let reply: DisplayReply
        do {
            reply = try JSONDecoder().decode(DisplayReply.self, from: data)
        } catch {
            throw IOSDeviceGenerationFailure.other("The screen size reply could not be read.")
        }
        guard reply.ok, let values = reply.values else {
            let message = reply.error?.message ?? "The screen size reply carried no values."
            switch reply.error?.kind {
            case "untrusted": throw IOSDeviceGenerationFailure.untrusted(message)
            case "locked": throw IOSDeviceGenerationFailure.locked(message)
            case "not_found": throw IOSDeviceGenerationFailure.notFound(message)
            default: throw IOSDeviceGenerationFailure.other(message)
            }
        }
        return IOSDeviceDisplayInfo(
            widthPixels: values.ScreenWidth.map { Int($0.rounded()) },
            heightPixels: values.ScreenHeight.map { Int($0.rounded()) },
            scale: values.ScreenScaleFactor,
            issues: values.issues ?? []
        )
    }

    /// The answer of a stop or close: returns when the stop was confirmed, throws otherwise.
    public static func decodeMediaAck(_ data: Data) throws {
        let reply: MediaAckReply
        do {
            reply = try JSONDecoder().decode(MediaAckReply.self, from: data)
        } catch {
            throw IOSDeviceMediaFailure.other("The media stop reply could not be read.")
        }
        guard reply.ok else {
            throw mediaFailure(reply.error, fallback: "The media stop was not confirmed.")
        }
    }

    /// The library's stream callback (kinds 1 parameter sets, 2 access unit, 3 stalled, 4 ended,
    /// 5 issue); `nil` for an unknown kind or malformed parameter sets (reported as `.issue` by the caller).
    public static func streamEvent(kind: Int32, data: Data, flags: UInt32, timestamp: UInt32) -> IOSDeviceStreamEvent? {
        switch kind {
        case 1:
            guard let sets = parameterSets(in: data) else { return nil }
            let visible = flags > 0 && timestamp > 0
                ? IOSDevicePixelSize(width: Int(flags), height: Int(timestamp))
                : nil
            return .parameterSets(vps: sets.vps, sps: sets.sps, pps: sets.pps, visiblePixels: visible)
        case 2:
            return .accessUnit(data, isSync: flags & 1 != 0, rtpTimestamp: timestamp)
        case 3:
            return .stalled(String(decoding: data, as: UTF8.self))
        case 4:
            return .ended(String(decoding: data, as: UTF8.self))
        case 5:
            return .issue(String(decoding: data, as: UTF8.self))
        default:
            return nil
        }
    }

    /// Splits VPS, SPS and PPS, each prefixed by its 4-byte big-endian length; `nil` unless the data is
    /// exactly those three non-empty NAL units.
    static func parameterSets(in data: Data) -> (vps: Data, sps: Data, pps: Data)? {
        let bytes = [UInt8](data)
        var sets: [Data] = []
        var offset = 0
        while offset + 4 <= bytes.count {
            let length = bytes[offset ..< offset + 4].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard length > 0, offset + length <= bytes.count else { return nil }
            sets.append(Data(bytes[offset ..< offset + length]))
            offset += length
        }
        guard offset == bytes.count, sets.count == 3 else { return nil }
        return (sets[0], sets[1], sets[2])
    }

    private static func mediaFailure(_ body: MediaErrorBody?, fallback: String) -> IOSDeviceMediaFailure {
        let message = body?.message ?? fallback
        if body?.tunnel == "lost" { return .tunnelLost(message) }
        switch body?.kind {
        case "unavailable": return .unavailable(message)
        case "refused": return .refused(message)
        case "kept": return .kept(message)
        case "timeout": return .timeout(message)
        default: return .other(message)
        }
    }
}
