import Foundation

struct KeyedArchiveEntry: Equatable, Sendable {
    let key: KeyedArchiveValue
    let value: KeyedArchiveValue
}

/// A value read from (or written to) an `NSKeyedArchiver` graph.
indirect enum KeyedArchiveValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int64)
    case real(Double)
    case string(String)
    case data(Data)
    case array([KeyedArchiveValue])
    /// Keys are values: the service keys attribute dictionaries by integer.
    case dictionary([KeyedArchiveEntry])
    case rect(x: Double, y: Double, width: Double, height: Double)
    case point(x: Double, y: Double)
    case object(AXPTranslationObject)
    case response(AXPTranslatorResponse)
    /// Any class the codec does not model, with its fields.
    case other(className: String, fields: [KeyedArchiveField])

    var integerValue: Int64? {
        switch self {
        case .integer(let value): return value
        case .real(let value): return Int64(exactly: value.rounded(.towardZero))
        case .bool(let value): return value ? 1 : 0
        default: return nil
        }
    }

    var unsignedValue: UInt64? { integerValue.map { UInt64(bitPattern: $0) } }

    var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .integer(let value): return value != 0
        default: return nil
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    /// Text of a value attribute: strings as they are, numbers in decimal.
    var text: String {
        switch self {
        case .string(let value): return value
        case .integer(let value): return String(value)
        case .real(let value): return String(value)
        case .bool(let value): return value ? "1" : "0"
        default: return ""
        }
    }

    /// Dictionary lookup by integer key (attribute numbers).
    func value(forIntegerKey key: Int64) -> KeyedArchiveValue? {
        guard case .dictionary(let entries) = self else { return nil }
        return entries.first {
            if case .string = $0.key { return false }
            return $0.key.integerValue == key
        }?.value
    }

    /// Dictionary lookup by string key.
    func value(forStringKey key: String) -> KeyedArchiveValue? {
        guard case .dictionary(let entries) = self else { return nil }
        return entries.first { $0.key.stringValue == key }?.value
    }

    func value(for attribute: AXPAttribute) -> KeyedArchiveValue? { value(forIntegerKey: attribute.rawValue) }
}

struct KeyedArchiveField: Equatable, Sendable {
    let name: String
    let value: KeyedArchiveValue
}

enum KeyedArchiveError: Error, Equatable, Sendable {
    case plist(BinaryPlistError)
    case malformed(String)
    case tooDeep
    /// Shared `UID`s expand into more objects than the archive's size allows (see `Resolver.maxResolves`).
    case tooLarge
}

/// Reads and writes the `NSKeyedArchiver` subset the remote accessibility service uses.
enum KeyedArchive {
    static func decode(_ data: Data) throws -> KeyedArchiveValue {
        let plist: BinaryPlistValue
        do { plist = try BinaryPlist.decode(data) } catch let error as BinaryPlistError {
            throw KeyedArchiveError.plist(error)
        }
        guard case .array(let objects)? = plist["$objects"] else { throw KeyedArchiveError.malformed("no $objects") }
        guard let top = plist["$top"], let root = top["root"] else { throw KeyedArchiveError.malformed("no root") }
        var resolver = Resolver(objects: objects, maxResolves: max(4_096, data.count * 4))
        return try resolver.resolve(root)
    }

    /// Archives a value as the root of a keyed archive.
    static func encode(_ value: KeyedArchiveValue) -> Data {
        var builder = KeyedArchiveBuilder()
        let root = builder.add(value)
        return builder.finish(root: root)
    }

    private struct Resolver {
        let objects: [BinaryPlistValue]
        /// Bound on the `UID`s resolved. The archiver shares objects by `UID` (the same instance encoded twice,
        /// `$null`), so a shared subtree is expanded once per reference; an honest archive stays within a small
        /// multiple of its size, while objects referencing the next level twice would expand to 2^depth
        /// without ever passing the depth bound.
        let maxResolves: Int
        var depth = 0
        var resolves = 0

        mutating func resolve(_ value: BinaryPlistValue) throws -> KeyedArchiveValue {
            guard case .uid(let uid) = value else { return try scalar(value) }
            guard uid < UInt64(objects.count) else { throw KeyedArchiveError.malformed("object out of range") }
            guard depth <= 200 else { throw KeyedArchiveError.tooDeep }
            resolves += 1
            guard resolves <= maxResolves else { throw KeyedArchiveError.tooLarge }
            depth += 1
            defer { depth -= 1 }
            return try resolveObject(objects[Int(uid)])
        }

        private mutating func scalar(_ value: BinaryPlistValue) throws -> KeyedArchiveValue {
            switch value {
            case .null: return .null
            case .bool(let flag): return .bool(flag)
            case .integer(let number): return .integer(number)
            case .real(let number): return .real(number)
            case .string(let text): return .string(text)
            case .data(let data): return .data(data)
            case .array(let items): return .array(try items.map { try resolve($0) })
            case .dictionary(let entries):
                return .other(
                    className: "",
                    fields: try entries.map { KeyedArchiveField(name: $0.key, value: try resolve($0.value)) })
            case .uid: throw KeyedArchiveError.malformed("unexpected uid")
            }
        }

        private mutating func list(_ value: BinaryPlistValue?) throws -> [KeyedArchiveValue] {
            guard case .array(let items)? = value else { return [] }
            return try items.map { try resolve($0) }
        }

        private mutating func field(_ object: BinaryPlistValue, _ key: String) throws -> KeyedArchiveValue {
            guard let value = object[key] else { return .null }
            return try resolve(value)
        }

        private func className(of object: BinaryPlistValue) -> String {
            guard case .uid(let uid)? = object["$class"], uid < UInt64(objects.count) else { return "" }
            return objects[Int(uid)]["$classname"]?.string ?? ""
        }

        private func numbers(_ text: String) -> [Double] {
            text.split(whereSeparator: { "{}, ".contains($0) }).compactMap { Double($0) }
        }

        private mutating func resolveObject(_ object: BinaryPlistValue) throws -> KeyedArchiveValue {
            if object.string == "$null" { return .null }
            guard case .dictionary = object, object["$class"] != nil else { return try scalar(object) }
            let name = className(of: object)
            switch name {
            case "NSDictionary", "NSMutableDictionary":
                let keys = try list(object["NS.keys"])
                let values = try list(object["NS.objects"])
                guard keys.count == values.count else { throw KeyedArchiveError.malformed("dictionary arity") }
                return .dictionary(zip(keys, values).map { KeyedArchiveEntry(key: $0, value: $1) })
            case "NSArray", "NSMutableArray", "NSSet", "NSMutableSet", "NSOrderedSet":
                return .array(try list(object["NS.objects"]))
            case "NSString", "NSMutableString":
                return try field(object, "NS.string")
            case "NSAttributedString", "NSMutableAttributedString":
                return try field(object, "NSString")
            case "NSData", "NSMutableData":
                return try field(object, "NS.data")
            case "NSValue" where object["NS.rectval"] != nil:
                let parts = numbers(try field(object, "NS.rectval").text)
                guard parts.count == 4 else { throw KeyedArchiveError.malformed("rect") }
                return .rect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            case "NSValue" where object["NS.pointval"] != nil:
                let parts = numbers(try field(object, "NS.pointval").text)
                guard parts.count == 2 else { throw KeyedArchiveError.malformed("point") }
                return .point(x: parts[0], y: parts[1])
            case "AXPTranslationObject":
                let identifier: UInt64
                switch try field(object, "objectID") {
                case .integer(let number): identifier = UInt64(bitPattern: number)
                default: identifier = 0
                }
                return .object(
                    AXPTranslationObject(
                        pid: try field(object, "pid").integerValue ?? 0,
                        objectID: identifier,
                        isApplicationElement: try field(object, "isApplicationElement").boolValue ?? false))
            case "AXPTranslatorResponse":
                var translation: AXPTranslationObject?
                if case .object(let value) = try field(object, "associatedTranslationObject") { translation = value }
                return .response(
                    AXPTranslatorResponse(
                        requestType: try field(object, "associatedRequestType").integerValue ?? 0,
                        attribute: try field(object, "attribute").integerValue ?? 0,
                        notification: try field(object, "notification").integerValue ?? 0,
                        error: try field(object, "error").integerValue ?? 0,
                        object: translation,
                        result: try field(object, "resultData")))
            default:
                guard case .dictionary(let entries) = object else { return .null }
                var fields: [KeyedArchiveField] = []
                for entry in entries where entry.key != "$class" {
                    fields.append(KeyedArchiveField(name: entry.key, value: try resolve(entry.value)))
                }
                return .other(className: name, fields: fields)
            }
        }
    }
}

/// Builds the object table of a keyed archive. Slot 0 is `$null`.
struct KeyedArchiveBuilder {
    private var objects: [BinaryPlistValue] = [.string("$null")]
    private var classes: [String: UInt64] = [:]

    /// Reserves a slot to fill once the object's own references exist (the root of a request).
    mutating func reserve() -> Int {
        objects.append(.null)
        return objects.count - 1
    }

    mutating func set(_ slot: Int, _ value: BinaryPlistValue) { objects[slot] = value }

    mutating func addPlist(_ value: BinaryPlistValue) -> Int {
        objects.append(value)
        return objects.count - 1
    }

    mutating func classReference(_ name: String) -> BinaryPlistValue {
        if let existing = classes[name] { return .uid(existing) }
        let slot = addPlist(
            .dictionary([
                BinaryPlistEntry(key: "$classname", value: .string(name)),
                BinaryPlistEntry(key: "$classes", value: .array([.string(name), .string("NSObject")])),
            ]))
        classes[name] = UInt64(slot)
        return .uid(UInt64(slot))
    }

    /// Adds an archivable value and returns its slot.
    mutating func add(_ value: KeyedArchiveValue) -> Int {
        switch value {
        case .null: return 0
        case .bool(let flag): return addPlist(.bool(flag))
        case .integer(let number): return addPlist(.integer(number))
        case .real(let number): return addPlist(.real(number))
        case .string(let text): return addPlist(.string(text))
        case .data(let data): return addPlist(.data(data))
        case .array(let items):
            let refs = items.map { BinaryPlistValue.uid(UInt64(add($0))) }
            return addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.objects", value: .array(refs)),
                    BinaryPlistEntry(key: "$class", value: classReference("NSArray")),
                ]))
        case .dictionary(let entries):
            var keys: [BinaryPlistValue] = []
            var values: [BinaryPlistValue] = []
            for entry in entries {
                keys.append(.uid(UInt64(add(entry.key))))
                values.append(.uid(UInt64(add(entry.value))))
            }
            return addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.keys", value: .array(keys)),
                    BinaryPlistEntry(key: "NS.objects", value: .array(values)),
                    BinaryPlistEntry(key: "$class", value: classReference("NSDictionary")),
                ]))
        case .point(let x, let y):
            let text = addPlist(.string("{\(Self.format(x)), \(Self.format(y))}"))
            return addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.pointval", value: .uid(UInt64(text))),
                    BinaryPlistEntry(key: "NS.special", value: .integer(1)),
                    BinaryPlistEntry(key: "$class", value: classReference("NSValue")),
                ]))
        case .rect(let x, let y, let width, let height):
            let text = addPlist(
                .string("{{\(Self.format(x)), \(Self.format(y))}, {\(Self.format(width)), \(Self.format(height))}}"))
            return addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.rectval", value: .uid(UInt64(text))),
                    BinaryPlistEntry(key: "NS.special", value: .integer(4)),
                    BinaryPlistEntry(key: "$class", value: classReference("NSValue")),
                ]))
        case .object, .response, .other:
            // The host never sends these; requests build their translation object by hand.
            return 0
        }
    }

    func finish(root: Int) -> Data {
        BinaryPlist.encode(
            .dictionary([
                BinaryPlistEntry(key: "$archiver", value: .string("NSKeyedArchiver")),
                BinaryPlistEntry(key: "$version", value: .integer(100_000)),
                BinaryPlistEntry(
                    key: "$top", value: .dictionary([BinaryPlistEntry(key: "root", value: .uid(UInt64(root)))])),
                BinaryPlistEntry(key: "$objects", value: .array(objects)),
            ]))
    }

    private static func format(_ number: Double) -> String {
        number == number.rounded() && abs(number) < 1e15 ? String(Int64(number)) : String(number)
    }
}
