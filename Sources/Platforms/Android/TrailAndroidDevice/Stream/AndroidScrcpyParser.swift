import Foundation
import TrailRuntime

/// Pure incremental parser for the pinned scrcpy video socket.
///
/// Partial units remain buffered, complete units are copied into value events, and both announced
/// payload size and retained bytes are independently bounded before allocation can grow.
public struct AndroidScrcpyParser: Sendable {
    private enum Stage: Sendable {
        case deviceName
        case codec(deviceName: String)
        case packets
    }

    private struct PendingPacket: Sendable {
        let kind: ScreenStreamChunkKind
        let presentationTimestamp: UInt64
        let payloadSize: Int
    }

    private let limits: AndroidScrcpyParserLimits
    private var stage: Stage = .deviceName
    private var storage = Data()
    private var readIndex = 0
    private var pendingPacket: PendingPacket?

    public init(limits: AndroidScrcpyParserLimits = .production) throws {
        guard limits.maximumPayloadBytes > 0,
              limits.maximumBufferedBytes >= limits.maximumPayloadBytes,
              limits.maximumBufferedBytes >= AndroidScrcpyProtocol.deviceNameLength
                + AndroidScrcpyProtocol.codecIdentifierLength
        else {
            throw AndroidScrcpyProtocolError.invalidLimits
        }
        self.limits = limits
        storage.reserveCapacity(min(limits.maximumBufferedBytes, 64 * 1_024))
    }

    public var bufferedByteCount: Int { storage.count - readIndex }

    public mutating func feed(_ bytes: Data) throws -> [AndroidScrcpyParserEvent] {
        guard !bytes.isEmpty else { return [] }
        compactIfUseful()
        let attempted = bufferedByteCount + bytes.count
        guard attempted <= limits.maximumBufferedBytes else {
            throw AndroidScrcpyProtocolError.bufferLimitExceeded(
                limit: limits.maximumBufferedBytes,
                attempted: attempted
            )
        }
        storage.append(bytes)

        var events: [AndroidScrcpyParserEvent] = []
        while true {
            switch stage {
            case .deviceName:
                guard available(AndroidScrcpyProtocol.deviceNameLength) else {
                    compactIfUseful()
                    return events
                }
                let rawName = consume(AndroidScrcpyProtocol.deviceNameLength)
                let nameBytes = rawName.prefix { $0 != 0 }
                guard let deviceName = String(data: nameBytes, encoding: .utf8),
                      !deviceName.isEmpty
                else {
                    throw AndroidScrcpyProtocolError.invalidDeviceName
                }
                stage = .codec(deviceName: deviceName)

            case let .codec(deviceName):
                guard available(AndroidScrcpyProtocol.codecIdentifierLength) else {
                    compactIfUseful()
                    return events
                }
                let bytes = consume(AndroidScrcpyProtocol.codecIdentifierLength)
                let codec = String(data: bytes, encoding: .ascii) ?? ""
                guard codec == AndroidScrcpyProtocol.h264CodecIdentifier else {
                    throw AndroidScrcpyProtocolError.unsupportedCodec(codec)
                }
                events.append(
                    .metadata(.init(deviceName: deviceName, codec: .h264))
                )
                stage = .packets

            case .packets:
                if let pendingPacket {
                    guard available(pendingPacket.payloadSize) else {
                        compactIfUseful()
                        return events
                    }
                    let payload = consume(pendingPacket.payloadSize)
                    events.append(
                        .video(
                            .init(
                                kind: pendingPacket.kind,
                                presentationTimestamp: pendingPacket.presentationTimestamp,
                                payload: payload
                            )
                        )
                    )
                    self.pendingPacket = nil
                    continue
                }

                guard available(AndroidScrcpyProtocol.packetHeaderLength) else {
                    compactIfUseful()
                    return events
                }
                let header = consume(AndroidScrcpyProtocol.packetHeaderLength)
                if header[header.startIndex] & AndroidScrcpyProtocol.sessionPacketFlag != 0 {
                    let width = Int(readUInt32BE(header, at: 4))
                    let height = Int(readUInt32BE(header, at: 8))
                    events.append(
                        .session(
                            try AndroidScrcpySessionGeometry(
                                pixelWidth: width,
                                pixelHeight: height
                            )
                        )
                    )
                    continue
                }

                let flaggedTimestamp = readUInt64BE(header, at: 0)
                let payloadSize = Int(readUInt32BE(header, at: 8))
                guard payloadSize > 0, payloadSize <= limits.maximumPayloadBytes else {
                    throw AndroidScrcpyProtocolError.invalidPayloadSize(
                        size: payloadSize,
                        limit: limits.maximumPayloadBytes
                    )
                }
                let first = header[header.startIndex]
                let kind: ScreenStreamChunkKind
                if first & AndroidScrcpyProtocol.configurationPacketFlag != 0 {
                    kind = .configuration
                } else if first & AndroidScrcpyProtocol.keyframePacketFlag != 0 {
                    kind = .keyframe
                } else {
                    kind = .delta
                }
                pendingPacket = PendingPacket(
                    kind: kind,
                    presentationTimestamp: flaggedTimestamp & ~AndroidScrcpyProtocol.packetFlagMask,
                    payloadSize: payloadSize
                )
            }
        }
    }

    private func available(_ count: Int) -> Bool {
        count >= 0 && bufferedByteCount >= count
    }

    private mutating func consume(_ count: Int) -> Data {
        let end = readIndex + count
        let result = Data(storage[readIndex ..< end])
        readIndex = end
        return result
    }

    private mutating func compactIfUseful() {
        guard readIndex > 0,
              readIndex == storage.count || readIndex >= 64 * 1_024
        else { return }
        storage = Data(storage[readIndex...])
        readIndex = 0
    }

    private func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        data[offset ..< offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }

    private func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        data[offset ..< offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}
