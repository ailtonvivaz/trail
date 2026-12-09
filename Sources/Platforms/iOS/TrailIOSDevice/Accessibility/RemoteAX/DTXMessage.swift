import Foundation

/// One DTX message: the framing of the Instruments-style services (`go-ios` `dtx_codec`, MIT, documents it).
struct DTXMessage: Equatable, Sendable {
    /// Message kinds seen on this service. Others are kept as raw values.
    static let acknowledgement: UInt32 = 0
    static let invoke: UInt32 = 2
    static let result: UInt32 = 3
    static let blockCompressed: UInt32 = 0x0707

    var identifier: UInt32
    var conversationIndex: UInt32
    var channel: Int32
    var expectsReply: Bool
    var kind: UInt32
    /// Auxiliary arguments, each the raw bytes of one typed value (archives for this service).
    var arguments: [Data]
    var payload: Data
    /// Size on the wire, header included (logging only: never the content).
    var wireBytes: Int = 0

    init(
        identifier: UInt32, conversationIndex: UInt32 = 0, channel: Int32 = 0, expectsReply: Bool = false,
        kind: UInt32, arguments: [Data] = [], payload: Data = Data(), wireBytes: Int = 0
    ) {
        self.identifier = identifier
        self.conversationIndex = conversationIndex
        self.channel = channel
        self.expectsReply = expectsReply
        self.kind = kind
        self.arguments = arguments
        self.payload = payload
        self.wireBytes = wireBytes
    }

    /// The selector of an invoke: the payload is an archived string.
    var selector: String? {
        guard !payload.isEmpty, case .string(let text)? = try? KeyedArchive.decode(payload) else { return nil }
        return text
    }
}

enum DTXError: Error, Equatable, Sendable {
    case outOfSync
    case frameTooLarge(Int)
    case malformedPayload
    /// Fragments of unfinished messages hold more bytes than `DTXCodec.maxPartialBytes` in total.
    case partialTooLarge
    /// More unfinished fragmented messages at once than `DTXCodec.maxPartialMessages`.
    case tooManyPartials
}

enum DTXCodec {
    static let magic: [UInt8] = [0x79, 0x5B, 0x3D, 0x1F]
    static let headerSize = 32
    static let maxFrameBytes = 256 * 1024 * 1024
    /// Ceiling for the bytes held by unfinished fragmented messages, all ids together. A fragmented AX tree
    /// reply is one message, and the largest real trees are a few MB, so 256 MiB (one frame's ceiling) leaves
    /// a wide margin while a hostile device cannot grow memory without bound by opening fragment series.
    static let maxPartialBytes = 256 * 1024 * 1024
    /// Ceiling for unfinished fragmented messages at once. The service has a handful of requests in flight
    /// (one AX walk plus notifications); 64 is far above that.
    static let maxPartialMessages = 64

    /// Invoke of `selector` with archived arguments, as the host sends it.
    static func invoke(
        identifier: UInt32, selector: String, arguments: [Data] = [], expectsReply: Bool
    ) -> Data {
        encode(
            DTXMessage(
                identifier: identifier, expectsReply: expectsReply, kind: DTXMessage.invoke, arguments: arguments,
                payload: KeyedArchive.encode(.string(selector))))
    }

    static func encode(_ message: DTXMessage) -> Data {
        var aux = Data()
        for argument in message.arguments {
            aux.appendLittleEndian(UInt32(0x0A))
            aux.appendLittleEndian(UInt32(0x02))
            aux.appendLittleEndian(UInt32(argument.count))
            aux.append(argument)
        }
        let auxWithHeader = aux.isEmpty ? 0 : UInt32(aux.count + 16)
        let length = UInt32(16) + auxWithHeader + UInt32(message.payload.count)
        var out = Data(capacity: headerSize + Int(length))
        out.append(contentsOf: magic)
        out.appendLittleEndian(UInt32(headerSize))
        out.appendLittleEndian(UInt16(0))
        out.appendLittleEndian(UInt16(1))
        out.appendLittleEndian(length)
        out.appendLittleEndian(message.identifier)
        out.appendLittleEndian(message.conversationIndex)
        out.appendLittleEndian(UInt32(bitPattern: message.channel))
        out.appendLittleEndian(UInt32(message.expectsReply ? 1 : 0))
        out.appendLittleEndian(message.kind)
        out.appendLittleEndian(auxWithHeader)
        out.appendLittleEndian(auxWithHeader + UInt32(message.payload.count))
        out.appendLittleEndian(UInt32(0))
        if !aux.isEmpty {
            out.appendLittleEndian(UInt32(496))
            out.appendLittleEndian(UInt32(0))
            out.appendLittleEndian(UInt32(aux.count))
            out.appendLittleEndian(UInt32(0))
            out.append(aux)
        }
        out.append(message.payload)
        return out
    }

    /// Splits the typed auxiliary values into raw argument bytes.
    static func parseArguments(_ bytes: Data) -> [Data] {
        var out: [Data] = []
        var cursor = bytes.startIndex
        func readUInt32() -> UInt32? {
            guard bytes.endIndex - cursor >= 4 else { return nil }
            defer { cursor += 4 }
            return bytes.readLittleEndianUInt32(at: cursor)
        }
        while let kind = readUInt32() {
            switch kind {
            case 0x0A:
                continue
            case 0x01, 0x02:
                guard let length = readUInt32(), bytes.endIndex - cursor >= Int(length) else { return out }
                out.append(Data(bytes[cursor..<cursor + Int(length)]))
                cursor += Int(length)
            case 0x03:
                guard bytes.endIndex - cursor >= 4 else { return out }
                out.append(Data(bytes[cursor..<cursor + 4]))
                cursor += 4
            case 0x06, 0x09:
                guard bytes.endIndex - cursor >= 8 else { return out }
                out.append(Data(bytes[cursor..<cursor + 8]))
                cursor += 8
            default:
                return out
            }
        }
        return out
    }
}

/// Reassembles messages from the byte stream of a connection: chunks arrive at arbitrary boundaries, and a
/// message may be split in fragments (the first fragment is a bare header, the rest carry the body).
struct DTXStreamDecoder: Sendable {
    private var buffer = Data()
    private var partial: [UInt32: Data] = [:]
    private var partialBytes = 0

    init() {}

    /// Feeds one chunk and returns every message completed by it.
    mutating func feed(_ chunk: Data) throws -> [DTXMessage] {
        buffer.append(chunk)
        var messages: [DTXMessage] = []
        while buffer.count >= DTXCodec.headerSize {
            let base = buffer.startIndex
            guard Array(buffer[base..<base + 4]) == DTXCodec.magic else { throw DTXError.outOfSync }
            let fragment = buffer.readLittleEndianUInt16(at: base + 8)
            let fragments = buffer.readLittleEndianUInt16(at: base + 10)
            let length = Int(buffer.readLittleEndianUInt32(at: base + 12))
            let identifier = buffer.readLittleEndianUInt32(at: base + 16)
            if fragments > 1, fragment == 0 {
                partialBytes -= partial.removeValue(forKey: identifier)?.count ?? 0
                guard partial.count < DTXCodec.maxPartialMessages else { throw DTXError.tooManyPartials }
                partial[identifier] = Data()
                buffer.removeFirst(DTXCodec.headerSize)
                continue
            }
            guard length <= DTXCodec.maxFrameBytes else { throw DTXError.frameTooLarge(length) }
            guard buffer.count >= DTXCodec.headerSize + length else { break }
            let header = Data(buffer[base..<base + DTXCodec.headerSize])
            var body = Data(buffer[base + DTXCodec.headerSize..<base + DTXCodec.headerSize + length])
            buffer.removeFirst(DTXCodec.headerSize + length)
            if fragments > 1 {
                if partial[identifier] == nil {
                    guard partial.count < DTXCodec.maxPartialMessages else { throw DTXError.tooManyPartials }
                }
                guard partialBytes + body.count <= DTXCodec.maxPartialBytes else { throw DTXError.partialTooLarge }
                partial[identifier, default: Data()].append(body)
                partialBytes += body.count
                guard fragment == fragments - 1 else { continue }
                body = partial.removeValue(forKey: identifier) ?? Data()
                partialBytes -= body.count
            }
            guard body.count >= 16 else { continue }
            let bodyBase = body.startIndex
            let kind = body.readLittleEndianUInt32(at: bodyBase)
            let auxLength = Int(body.readLittleEndianUInt32(at: bodyBase + 4))
            let total = Int(body.readLittleEndianUInt32(at: bodyBase + 8))
            guard 16 + total <= body.count, auxLength <= total else { throw DTXError.malformedPayload }
            let arguments =
                auxLength > 16 ? DTXCodec.parseArguments(Data(body[bodyBase + 32..<bodyBase + 16 + auxLength])) : []
            messages.append(
                DTXMessage(
                    identifier: identifier,
                    conversationIndex: header.readLittleEndianUInt32(at: 20),
                    channel: Int32(bitPattern: header.readLittleEndianUInt32(at: 24)),
                    expectsReply: header.readLittleEndianUInt32(at: 28) == 1,
                    kind: kind,
                    arguments: arguments,
                    payload: Data(body[bodyBase + 16 + auxLength..<bodyBase + 16 + total]),
                    wireBytes: DTXCodec.headerSize + body.count))
        }
        return messages
    }
}

extension Data {
    fileprivate mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    fileprivate func readLittleEndianUInt32(at index: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 | UInt32(self[index + $1]) << UInt32($1 * 8) }
    }

    fileprivate func readLittleEndianUInt16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }
}
