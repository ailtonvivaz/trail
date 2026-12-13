import Foundation

/// Request types of `AXPTranslatorRequest` (`requestType`). Type 11 (tree dump) is deliberately absent: the
/// service drops the connection when the host sends it, so the client has no way to ask for it.
enum AXPRequestType: Int64, Sendable {
    case applicationObject = 1
    case attribute = 2
    case canSetAttribute = 3
    case frontmostApplication = 4
    case attributes = 5
    case hitTest = 6
    case action = 7
    case setAttribute = 8
    case supportedActions = 9
}

/// Attribute numbers of the `AXPTranslator` vocabulary the Trail reads.
enum AXPAttribute: Int64, CaseIterable, Sendable {
    case children = 8
    case navigationOrder = 9
    case frame = 21
    case help = 23
    case identifier = 25
    case isElement = 26
    case isEnabled = 27
    case isFocused = 28
    case isSelected = 30
    case isVisible = 32
    case label = 33
    case placeholder = 42
    case role = 45
    case value = 53
    case automationType = 61
    case valueDescription = 64
    case isRemote = 66
    case remotePID = 69
    case traits = 77

    /// Attributes asked for each element of a walk, one request per element.
    static let walk: [AXPAttribute] = [
        .children, .navigationOrder, .frame, .label, .value, .isElement, .identifier, .automationType, .traits,
        .isEnabled, .isSelected, .isFocused, .placeholder, .valueDescription, .isVisible, .isRemote, .remotePID,
        .role, .help,
    ]
}

/// Identity of an accessibility element on the phone: its process and an opaque object id.
struct AXPTranslationObject: Hashable, Sendable {
    let pid: Int64
    let objectID: UInt64
    let isApplicationElement: Bool
}

/// The phone's answer to one request, or one of its notifications.
struct AXPTranslatorResponse: Equatable, Sendable {
    let requestType: Int64
    let attribute: Int64
    let notification: Int64
    let error: Int64
    let object: AXPTranslationObject?
    let result: KeyedArchiveValue
}

struct AXPTranslatorRequest: Sendable {
    var type: AXPRequestType
    var attribute: Int64 = 0
    var action: Int64 = 0
    var object: AXPTranslationObject?
    var parameters: KeyedArchiveValue?

    /// Request for the attributes of one element (type 5).
    static func attributes(of object: AXPTranslationObject, _ attributes: [AXPAttribute] = AXPAttribute.walk) -> Self {
        Self(
            type: .attributes, object: object,
            parameters: .dictionary([
                KeyedArchiveEntry(
                    key: .string("attributes"), value: .array(attributes.map { .integer($0.rawValue) }))
            ]))
    }

    /// Request for the root element of the app with process id `pid` (type 1).
    static func applicationObject(pid: Int64) -> Self {
        Self(
            type: .applicationObject,
            parameters: .dictionary([KeyedArchiveEntry(key: .string("pid"), value: .integer(pid))]))
    }

    /// Request for the element at a point of the screen (type 6), in the UI's coordinate space. The
    /// service wants a throwaway translation object (pid 0, random id) and the display id.
    static func hitTest(at point: CGPoint) -> Self {
        Self(
            type: .hitTest,
            object: AXPTranslationObject(pid: 0, objectID: UInt64.random(in: 1...UInt64.max), isApplicationElement: false),
            parameters: .dictionary([
                KeyedArchiveEntry(key: .string("point"), value: .point(x: Double(point.x), y: Double(point.y))),
                KeyedArchiveEntry(key: .string("displayId"), value: .integer(0)),
            ]))
    }
}

enum AXPCodec {
    /// `clientType` sent in every request: the automation view of the tree.
    static let automationClientType: Int64 = 2

    /// Archives the request the way `processDataFromHost:` wants it: the request archive, wrapped as `NSData`
    /// in a second archive.
    static func encodeHostPayload(_ request: AXPTranslatorRequest, clientType: Int64 = automationClientType) -> Data {
        KeyedArchive.encode(.data(encodeRequest(request, clientType: clientType)))
    }

    static func encodeRequest(_ request: AXPTranslatorRequest, clientType: Int64 = automationClientType) -> Data {
        var builder = KeyedArchiveBuilder()
        let root = builder.reserve()
        var fields: [BinaryPlistEntry] = [
            BinaryPlistEntry(key: "requestType", value: .integer(request.type.rawValue)),
            BinaryPlistEntry(key: "attributeType", value: .integer(request.attribute)),
            BinaryPlistEntry(key: "actionType", value: .integer(request.action)),
            BinaryPlistEntry(key: "clientType", value: .integer(clientType)),
        ]
        if let object = request.object {
            let objectID = builder.addPlist(.integer(Int64(bitPattern: object.objectID)))
            let translation: [BinaryPlistEntry] = [
                BinaryPlistEntry(key: "$class", value: builder.classReference("AXPTranslationObject")),
                BinaryPlistEntry(key: "bridgeDelegateToken", value: .uid(0)),
                BinaryPlistEntry(key: "didPopuldateAppInfo", value: .bool(false)),
                BinaryPlistEntry(key: "isApplicationElement", value: .bool(object.isApplicationElement)),
                BinaryPlistEntry(key: "objectID", value: .uid(UInt64(objectID))),
                BinaryPlistEntry(key: "pid", value: .integer(object.pid)),
                BinaryPlistEntry(key: "rawElementData", value: .uid(0)),
            ]
            fields.append(
                BinaryPlistEntry(key: "translation", value: .uid(UInt64(builder.addPlist(.dictionary(translation))))))
        } else {
            fields.append(BinaryPlistEntry(key: "translation", value: .uid(0)))
        }
        if let parameters = request.parameters {
            fields.append(BinaryPlistEntry(key: "parameters", value: .uid(UInt64(builder.add(parameters)))))
        } else {
            fields.append(BinaryPlistEntry(key: "parameters", value: .uid(0)))
        }
        fields.append(BinaryPlistEntry(key: "$class", value: builder.classReference("AXPTranslatorRequest")))
        builder.set(root, .dictionary(fields))
        return builder.finish(root: root)
    }

    /// Decodes the argument of `processDataFromRemoteDevice:` (archive of `NSData` holding an archived
    /// response). `nil` when the bytes are not that shape.
    static func decodeRemotePayload(_ argument: Data) -> AXPTranslatorResponse? {
        guard case .data(let inner)? = try? KeyedArchive.decode(argument),
            case .response(let response)? = try? KeyedArchive.decode(inner)
        else { return nil }
        return response
    }
}
