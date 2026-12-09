import Foundation
import Testing

@testable import TrailIOSDevice

@Suite("Remote AX codec", .timeLimit(.minutes(1)))
struct RemoteAXCodecTests {
    @Test("Binary plist roundtrips every value kind")
    func plistRoundtrip() throws {
        let value = BinaryPlistValue.dictionary([
            BinaryPlistEntry(key: "text", value: .string("olá, mundo")),
            BinaryPlistEntry(key: "ascii", value: .string("hello")),
            BinaryPlistEntry(key: "flag", value: .bool(true)),
            BinaryPlistEntry(key: "small", value: .integer(7)),
            BinaryPlistEntry(key: "big", value: .integer(Int64(bitPattern: UInt64.max - 3))),
            BinaryPlistEntry(key: "negative", value: .integer(-5)),
            BinaryPlistEntry(key: "real", value: .real(1.5)),
            BinaryPlistEntry(key: "data", value: .data(Data([1, 2, 3]))),
            BinaryPlistEntry(key: "uid", value: .uid(300)),
            BinaryPlistEntry(key: "long", value: .string(String(repeating: "x", count: 40))),
            BinaryPlistEntry(key: "list", value: .array((0..<300).map { .integer(Int64($0)) })),
        ])
        #expect(try BinaryPlist.decode(BinaryPlist.encode(value)) == value)
    }

    @Test("Binary plist rejects garbage")
    func plistRejectsGarbage() {
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(Data("nope".utf8)) }
        var truncated = BinaryPlist.encode(.array([.string("abc")]))
        truncated.removeLast(10)
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(truncated) }
    }

    @Test("Keyed archive roundtrips the values the host sends")
    func archiveRoundtrip() throws {
        let value = KeyedArchiveValue.dictionary([
            KeyedArchiveEntry(key: .string("attributes"), value: .array([.integer(8), .integer(21)])),
            KeyedArchiveEntry(key: .string("point"), value: .point(x: 10.5, y: 20)),
            KeyedArchiveEntry(key: .string("text"), value: .string("hi")),
        ])
        #expect(try KeyedArchive.decode(KeyedArchive.encode(value)) == value)
        #expect(try KeyedArchive.decode(KeyedArchive.encode(.bool(true))) == .bool(true))
        #expect(try KeyedArchive.decode(KeyedArchive.encode(.data(Data([9])))) == .data(Data([9])))
    }

    @Test("Request archive carries the translation object and type")
    func requestArchive() throws {
        let object = AXPTranslationObject(pid: 42, objectID: UInt64.max - 1, isApplicationElement: true)
        let archived = AXPCodec.encodeRequest(.attributes(of: object))
        guard case .other(let name, let fields) = try KeyedArchive.decode(archived) else {
            Issue.record("request did not decode as an object")
            return
        }
        #expect(name == "AXPTranslatorRequest")
        let byName = Dictionary(uniqueKeysWithValues: fields.map { ($0.name, $0.value) })
        #expect(byName["requestType"] == .integer(5))
        #expect(byName["clientType"] == .integer(2))
        guard case .object(let decoded)? = byName["translation"].map(Self.translationObject) ?? nil else {
            Issue.record("no translation object")
            return
        }
        #expect(decoded == object)
    }

    /// The generic decoder keeps unknown classes as `.other`; a request's translation is one `AXPTranslationObject`.
    private static func translationObject(_ value: KeyedArchiveValue) -> KeyedArchiveValue? { value }

    @Test("DTX message roundtrips with arguments, across arbitrary chunk boundaries")
    func dtxRoundtrip() throws {
        let message = DTXMessage(
            identifier: 9, conversationIndex: 1, channel: -2, expectsReply: true, kind: DTXMessage.invoke,
            arguments: [Data([1, 2, 3]), Data(repeating: 7, count: 100)], payload: KeyedArchive.encode(.string("hi")))
        let wire = DTXCodec.encode(message)
        for chunk in [1, 3, 31, 32, 33, wire.count] {
            var decoder = DTXStreamDecoder()
            var out: [DTXMessage] = []
            var index = 0
            while index < wire.count {
                let end = min(index + chunk, wire.count)
                out += try decoder.feed(wire[index..<end])
                index = end
            }
            #expect(out.count == 1)
            #expect(out.first?.identifier == 9)
            #expect(out.first?.channel == -2)
            #expect(out.first?.expectsReply == true)
            #expect(out.first?.arguments == message.arguments)
            #expect(out.first?.selector == "hi")
        }
    }

    @Test("DTX reassembles a fragmented message")
    func dtxFragments() throws {
        let full = DTXCodec.encode(
            DTXMessage(identifier: 5, kind: DTXMessage.invoke, payload: KeyedArchive.encode(.string("frag"))))
        let body = full.dropFirst(DTXCodec.headerSize)
        let half = body.count / 2
        func header(fragment: UInt16, length: Int) -> Data {
            var data = Data(full.prefix(DTXCodec.headerSize))
            data[8] = UInt8(fragment & 0xFF)
            data[10] = 3
            for (offset, byte) in withUnsafeBytes(of: UInt32(length).littleEndian, Array.init).enumerated() {
                data[12 + offset] = byte
            }
            return data
        }
        var wire = header(fragment: 0, length: body.count)
        wire += header(fragment: 1, length: half) + body.prefix(half)
        wire += header(fragment: 2, length: body.count - half) + body.dropFirst(half)
        var decoder = DTXStreamDecoder()
        let out = try decoder.feed(wire)
        #expect(out.count == 1)
        #expect(out.first?.selector == "frag")
    }

    @Test("DTX detects a stream out of sync")
    func dtxOutOfSync() {
        var decoder = DTXStreamDecoder()
        #expect(throws: DTXError.outOfSync) { try decoder.feed(Data(repeating: 0, count: 40)) }
    }

    @Test("Recorded Settings session decodes: selectors match the probe's index")
    func recordedSession() throws {
        let fixture = try RemoteAXFixture("settings-accessibility")
        var decoder = DTXStreamDecoder()
        var received: [DTXMessage] = []
        for entry in fixture.entries(direction: "rx") {
            received += try decoder.feed(fixture.bytes(entry))
        }
        let expectedRx = fixture.entries(direction: "rx").filter { ($0.fragments ?? 1) <= 1 || $0.fragment == ($0.fragments ?? 1) - 1 }
        #expect(received.count == expectedRx.count)
        let selectors = received.compactMap(\.selector)
        #expect(selectors.contains("hostAPIVersion"))
        #expect(selectors.contains("_notifyOfPublishedCapabilities:"))

        var sender = DTXStreamDecoder()
        var sent: [DTXMessage] = []
        for entry in fixture.entries(direction: "tx") { sent += try sender.feed(fixture.bytes(entry)) }
        // The fixture keeps the handshake, the front-app and tree exchange and one attributes request
        // out of a longer session, so two `processDataFromHost:` sends remain.
        #expect(sent.compactMap(\.selector).filter { $0 == "processDataFromHost:" }.count == 2)
        #expect(sent.compactMap(\.selector).contains("clientNeedsAccessibility:"))
    }

    @Test("Recorded responses decode into AXP responses with elements")
    func recordedResponses() throws {
        let fixture = try RemoteAXFixture("settings-accessibility")
        var decoder = DTXStreamDecoder()
        var responses: [AXPTranslatorResponse] = []
        for entry in fixture.entries(direction: "rx") {
            for message in try decoder.feed(fixture.bytes(entry)) where message.selector == "processDataFromRemoteDevice:" {
                if let argument = message.arguments.first, let response = AXPCodec.decodeRemotePayload(argument) {
                    responses.append(response)
                }
            }
        }
        #expect(!responses.isEmpty)
        let attributes = responses.filter { $0.requestType == AXPRequestType.attributes.rawValue && $0.notification == 0 }
        #expect(!attributes.isEmpty)
        let withFrame = attributes.filter { if case .rect? = $0.result.value(for: .frame) { true } else { false } }
        #expect(!withFrame.isEmpty)
        // Pushed trees carry the element each attribute answer belongs to.
        let dumps = responses.compactMap { $0.result.value(forStringKey: "treeDump") }
        #expect(dumps.contains { if case .array(let list) = $0 { list.contains { if case .response(let r) = $0 { r.object != nil } else { false } } } else { false } })
        #expect(attributes.contains { !($0.result.value(for: .label)?.text ?? "").isEmpty })
    }

    /// A bplist whose array `i` references array `i + 1` twice: tiny on disk, 2^levels objects expanded.
    private static func sharedArrayChain(levels: Int) -> Data {
        var body = [UInt8]("bplist00".utf8)
        var offsets: [Int] = []
        for index in 0..<levels {
            offsets.append(body.count)
            body += [0xA2, UInt8(index + 1), UInt8(index + 1)]
        }
        offsets.append(body.count)
        body.append(0xA0)
        let table = body.count
        for offset in offsets { body += [UInt8(offset >> 8), UInt8(offset & 0xFF)] }
        func bigEndian(_ value: Int) -> [UInt8] { (0..<8).reversed().map { UInt8((value >> ($0 * 8)) & 0xFF) } }
        body += [0, 0, 0, 0, 0, 0, 2, 1] + bigEndian(offsets.count) + bigEndian(0) + bigEndian(table)
        return Data(body)
    }

    @Test("Binary plist refuses shared containers that would expand exponentially, before expanding them")
    func plistRefusesExponentialSharing() throws {
        let shallow = try BinaryPlist.decode(Self.sharedArrayChain(levels: 2))
        #expect(shallow == .array([.array([.array([]), .array([])]), .array([.array([]), .array([])])]))
        #expect(throws: BinaryPlistError.tooLarge) { try BinaryPlist.decode(Self.sharedArrayChain(levels: 40)) }
    }

    @Test("Keyed archive refuses shared UIDs that would expand exponentially, before expanding them")
    func archiveRefusesExponentialSharing() {
        let levels = 40
        var objects: [BinaryPlistValue] = [
            .string("$null"),
            .dictionary([BinaryPlistEntry(key: "$classname", value: .string("NSArray"))]),
        ]
        for level in 0..<levels {
            let next = UInt64(objects.count + 1)
            let children: [BinaryPlistValue] = level == levels - 1 ? [] : [.uid(next), .uid(next)]
            objects.append(.dictionary([
                BinaryPlistEntry(key: "$class", value: .uid(1)),
                BinaryPlistEntry(key: "NS.objects", value: .array(children)),
            ]))
        }
        let archive = BinaryPlist.encode(.dictionary([
            BinaryPlistEntry(key: "$archiver", value: .string("NSKeyedArchiver")),
            BinaryPlistEntry(key: "$objects", value: .array(objects)),
            BinaryPlistEntry(key: "$top", value: .dictionary([BinaryPlistEntry(key: "root", value: .uid(2))])),
            BinaryPlistEntry(key: "$version", value: .integer(100_000)),
        ]))
        #expect(throws: KeyedArchiveError.tooLarge) { try KeyedArchive.decode(archive) }
    }

    // MARK: Adversarial input (S-10, S-11)

    /// A minimal valid plist whose single object is `object`, with a hand-built trailer (offsetSize 1, refSize 1).
    private static func plist(object: [UInt8]) -> Data {
        var bytes = [UInt8]("bplist00".utf8) + object
        let tableOffset = bytes.count
        bytes.append(8)
        bytes += [UInt8](repeating: 0, count: 6) + [1, 1]
        bytes += withUnsafeBytes(of: UInt64(1).bigEndian, Array.init)
        bytes += withUnsafeBytes(of: UInt64(0).bigEndian, Array.init)
        bytes += withUnsafeBytes(of: UInt64(tableOffset).bigEndian, Array.init)
        return Data(bytes)
    }

    @Test("Binary plist lengths from the device never trap", arguments: [
        UInt8(0x40), 0x50, 0x60, 0xA0, 0xD0,
    ])
    func plistHugeLengths(marker: UInt8) {
        // 0xF nibble, then an 8-byte integer holding Int.max, UInt64.max and a value near Int.max / 2.
        for length in [UInt64(Int.max), UInt64.max, UInt64(Int.max) / 2, UInt64(Int.max) / 2 + 1] {
            let object: [UInt8] = [marker | 0x0F, 0x13] + withUnsafeBytes(of: length.bigEndian, Array.init)
            #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(Self.plist(object: object)) }
        }
    }

    @Test("Binary plist rejects trailers with bad sizes, offsets and counts")
    func plistBadTrailer() {
        let good = BinaryPlist.encode(.array([.string("abc")]))
        func patched(_ index: Int, _ value: UInt8) -> Data {
            var data = good
            data[data.count - 32 + index] = value
            return data
        }
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(6, 0)) }  // offsetSize 0
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(7, 0)) }  // refSize 0
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(6, 255)) }  // offsetSize huge
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(7, 255)) }  // refSize huge
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(8, 0x7F)) }  // count huge
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(16, 0x7F)) }  // top out of range
        #expect(throws: BinaryPlistError.self) { try BinaryPlist.decode(patched(24, 0x7F)) }  // table offset huge
    }

    @Test("DTX answers the largest conversation index without overflowing")
    func dtxConversationIndexMax() throws {
        let message = DTXMessage(identifier: 1, conversationIndex: UInt32.max, kind: DTXMessage.invoke)
        var decoder = DTXStreamDecoder()
        let out = try decoder.feed(DTXCodec.encode(message))
        #expect(out.first?.conversationIndex == UInt32.max)
        #expect(out.first.map { $0.conversationIndex &+ 1 } == 0)
    }

    private static func fragmentHeader(identifier: UInt32, fragment: UInt16, length: Int) -> Data {
        var data = Data(DTXCodec.encode(DTXMessage(identifier: identifier, kind: DTXMessage.invoke)).prefix(DTXCodec.headerSize))
        data[8] = UInt8(fragment & 0xFF)
        data[9] = UInt8(fragment >> 8)
        data[10] = 0xFF
        data[11] = 0xFF
        for (offset, byte) in withUnsafeBytes(of: UInt32(length).littleEndian, Array.init).enumerated() {
            data[12 + offset] = byte
        }
        for (offset, byte) in withUnsafeBytes(of: identifier.littleEndian, Array.init).enumerated() {
            data[16 + offset] = byte
        }
        return data
    }

    @Test("DTX caps simultaneous partial messages")
    func dtxPartialMessageCap() throws {
        var decoder = DTXStreamDecoder()
        for identifier in 0..<UInt32(DTXCodec.maxPartialMessages) {
            _ = try decoder.feed(Self.fragmentHeader(identifier: identifier, fragment: 0, length: 0))
        }
        #expect(throws: DTXError.tooManyPartials) {
            try decoder.feed(Self.fragmentHeader(identifier: 9_999, fragment: 0, length: 0))
        }
    }

    @Test("DTX caps the total bytes held by partial messages")
    func dtxPartialByteCap() throws {
        var decoder = DTXStreamDecoder()
        let chunk = 16 * 1024 * 1024
        let body = Data(repeating: 0, count: chunk)
        var thrown: DTXError?
        for identifier in 0..<UInt32(DTXCodec.maxPartialBytes / chunk + 2) {
            do {
                _ = try decoder.feed(Self.fragmentHeader(identifier: identifier, fragment: 0, length: 0))
                _ = try decoder.feed(Self.fragmentHeader(identifier: identifier, fragment: 1, length: chunk) + body)
            } catch let error as DTXError {
                thrown = error
                break
            }
        }
        #expect(thrown == .partialTooLarge)
    }
}
