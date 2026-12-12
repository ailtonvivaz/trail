import Foundation
import Synchronization

@testable import TrailIOSDevice

/// The test-side encoder of what the phone sends: an archived `AXPTranslatorResponse`, wrapped as the argument of
/// `processDataFromRemoteDevice:` (archive of `NSData` holding the response archive). The sources only decode it.
enum AXPResponseEncoder {
    static func response(
        requestType: Int64, error: Int64 = 0, object: AXPTranslationObject? = nil, result: KeyedArchiveValue = .null
    ) -> Data {
        var builder = KeyedArchiveBuilder()
        let root = builder.reserve()
        var fields: [BinaryPlistEntry] = [
            BinaryPlistEntry(key: "associatedRequestType", value: .integer(requestType)),
            BinaryPlistEntry(key: "attribute", value: .integer(0)),
            BinaryPlistEntry(key: "notification", value: .integer(0)),
            BinaryPlistEntry(key: "error", value: .integer(error)),
        ]
        fields.append(BinaryPlistEntry(key: "resultData", value: .uid(UInt64(add(result, to: &builder)))))
        if let object {
            fields.append(
                BinaryPlistEntry(key: "associatedTranslationObject", value: .uid(UInt64(addObject(object, to: &builder)))))
        }
        fields.append(BinaryPlistEntry(key: "$class", value: builder.classReference("AXPTranslatorResponse")))
        builder.set(root, .dictionary(fields))
        return builder.finish(root: root)
    }

    /// The bytes of the whole DTX invoke the phone sends for one answer.
    static func wire(
        identifier: UInt32, requestType: Int64, error: Int64 = 0, object: AXPTranslationObject? = nil,
        result: KeyedArchiveValue = .null
    ) -> Data {
        let inner = response(requestType: requestType, error: error, object: object, result: result)
        return DTXCodec.invoke(
            identifier: identifier, selector: "processDataFromRemoteDevice:",
            arguments: [KeyedArchive.encode(.data(inner))], expectsReply: false)
    }

    /// Like `KeyedArchiveBuilder.add`, but also archives translation objects, nested anywhere in the value.
    private static func add(_ value: KeyedArchiveValue, to builder: inout KeyedArchiveBuilder) -> Int {
        switch value {
        case .object(let object):
            return addObject(object, to: &builder)
        case .array(let items):
            let refs = items.map { BinaryPlistValue.uid(UInt64(add($0, to: &builder))) }
            return builder.addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.objects", value: .array(refs)),
                    BinaryPlistEntry(key: "$class", value: builder.classReference("NSArray")),
                ]))
        case .dictionary(let entries):
            var keys: [BinaryPlistValue] = []
            var values: [BinaryPlistValue] = []
            for entry in entries {
                keys.append(.uid(UInt64(add(entry.key, to: &builder))))
                values.append(.uid(UInt64(add(entry.value, to: &builder))))
            }
            return builder.addPlist(
                .dictionary([
                    BinaryPlistEntry(key: "NS.keys", value: .array(keys)),
                    BinaryPlistEntry(key: "NS.objects", value: .array(values)),
                    BinaryPlistEntry(key: "$class", value: builder.classReference("NSDictionary")),
                ]))
        default:
            return builder.add(value)
        }
    }

    private static func addObject(_ object: AXPTranslationObject, to builder: inout KeyedArchiveBuilder) -> Int {
        let objectID = builder.addPlist(.integer(Int64(bitPattern: object.objectID)))
        return builder.addPlist(
            .dictionary([
                BinaryPlistEntry(key: "isApplicationElement", value: .bool(object.isApplicationElement)),
                BinaryPlistEntry(key: "objectID", value: .uid(UInt64(objectID))),
                BinaryPlistEntry(key: "pid", value: .integer(object.pid)),
                BinaryPlistEntry(key: "$class", value: builder.classReference("AXPTranslationObject")),
            ]))
    }
}

/// A scripted remote accessibility service of a phone: answers the handshake, decodes every
/// `processDataFromHost:` request and answers it from a configured tree. `silent` swallows the requests (the
/// handshake still works, like a stuck `axauditd` that accepts connections).
final class FakeRemoteAXService: IOSDeviceRemoteAXOpening, @unchecked Sendable {
    struct Element: Sendable {
        var label = ""
        var identifier = ""
        /// In points, in the UI's orientation: x, y, width, height.
        var frame: (Double, Double, Double, Double)?
        var children: [UInt64] = []
        var automationType: Int64 = 1
        var isVisible = true
        // Added by the element-input tests: what a field holds, whether it has focus, and live values.
        var value = ""
        var placeholder = ""
        var traits: UInt64 = 0
        var setValue: (@Sendable (String) -> Bool)?
        var traitsProvider: (@Sendable () -> UInt64)?
        var isEnabled = true
        var isFocused = false
        /// When set, answers the value at each read (a field the keys of the test change).
        var valueProvider: (@Sendable () -> String)?
        var isFocusedProvider: (@Sendable () -> Bool)?
    }

    private struct State {
        var elements: [UInt64: Element] = [:]
        /// App root object id by process id (type 1 answers).
        var appRoots: [Int64: UInt64] = [:]
        var silent = false
        var openFailure: IOSDeviceByteTransportFailure?
        var transports: [FakeByteTransport] = []
        var requestTypes: [Int64] = []
        var requestedPIDs: [Int64] = []
        var nextIdentifier: UInt32 = 200
        /// Which element answers a hit test at a point in the UI's space (type 6); nil = nothing there.
        var hit: (@Sendable (CGPoint) -> UInt64?)?
        var hitPoints: [CGPoint] = []
        /// The process that draws an element, when not this service's app (a system alert over it).
        var owners: [UInt64: Int64] = [:]
    }

    private let state = Mutex(State())
    /// Pid stamped on the elements the test adds.
    let pid: Int64

    init(pid: Int64 = 4242) { self.pid = pid }

    // MARK: Configuration

    func add(_ id: UInt64, _ element: Element = Element()) {
        state.withLock { $0.elements[id] = element }
    }

    func update(_ id: UInt64, _ change: (inout Element) -> Void) {
        state.withLock { state in
            guard var element = state.elements[id] else { return }
            change(&element)
            state.elements[id] = element
        }
    }

    /// The root element of the app with `pid` (default: this service's), answered to a type 1 request.
    func setAppRoot(_ id: UInt64, pid: Int64? = nil) {
        state.withLock { $0.appRoots[pid ?? self.pid] = id }
    }

    func setHit(_ hit: (@Sendable (CGPoint) -> UInt64?)?) { state.withLock { $0.hit = hit } }
    /// Says element `id` is drawn by another process (`pid`): a hit test on it answers that pid.
    func setOwner(_ id: UInt64, pid: Int64) { state.withLock { $0.owners[id] = pid } }
    /// The point of every hit test received, in order.
    var hitPoints: [CGPoint] { state.withLock { $0.hitPoints } }

    func setSilent(_ silent: Bool) { state.withLock { $0.silent = silent } }

    // MARK: Observation

    var transports: [FakeByteTransport] { state.withLock { $0.transports } }
    /// The type of every `processDataFromHost:` request received, in order, over every connection.
    var requestTypes: [Int64] { state.withLock { $0.requestTypes } }
    /// The `pid` parameter of every type 1 request.
    var requestedPIDs: [Int64] { state.withLock { $0.requestedPIDs } }
    var requestCount: Int { requestTypes.count }

    // MARK: IOSDeviceRemoteAXOpening

    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport {
        if let failure = state.withLock({ $0.openFailure }) { throw failure }
        let transport = FakeByteTransport { [self] message in script(message) }
        state.withLock { $0.transports.append(transport) }
        return transport
    }

    // MARK: Script

    private func script(_ message: DTXMessage) -> [Data] {
        if let reply = RemoteAXScripts.handshake(message) { return reply }
        guard message.selector == "processDataFromHost:", let argument = message.arguments.first,
            case .data(let inner)? = try? KeyedArchive.decode(argument),
            case .other(className: "AXPTranslatorRequest", let fields)? = try? KeyedArchive.decode(inner)
        else { return [] }
        func field(_ name: String) -> KeyedArchiveValue? { fields.first { $0.name == name }?.value }
        let type = field("requestType")?.integerValue ?? 0
        var requestedPID: Int64?
        if case .integer(let value)? = field("parameters")?.value(forStringKey: "pid") { requestedPID = value }
        var target: AXPTranslationObject?
        if case .object(let object)? = field("translation") { target = object }
        var hitPoint: CGPoint?
        if case .point(let x, let y)? = field("parameters")?.value(forStringKey: "point") { hitPoint = CGPoint(x: x, y: y) }
        return state.withLock { state -> [Data] in
            state.requestTypes.append(type)
            if let requestedPID { state.requestedPIDs.append(requestedPID) }
            guard !state.silent else { return [] }
            state.nextIdentifier += 1
            let identifier = state.nextIdentifier
            switch AXPRequestType(rawValue: type) {
            case .applicationObject:
                let root = requestedPID.flatMap { pid in state.appRoots[pid].map { (pid, $0) } }
                let object = root.map { AXPTranslationObject(pid: $0.0, objectID: $0.1, isApplicationElement: true) }
                return [
                    AXPResponseEncoder.wire(
                        identifier: identifier, requestType: type, result: object.map { .object($0) } ?? .null)
                ]
            case .canSetAttribute, .setAttribute:
                guard field("attributeType")?.integerValue == 53, let target,
                      let setter = state.elements[target.objectID]?.setValue else {
                    return [AXPResponseEncoder.wire(identifier: identifier, requestType: type, error: 1)]
                }
                let value = field("parameters")?.value(forStringKey: "value")?.stringValue
                let accepted = type == 3 || (type == 8 && value.map(setter) == true)
                return [AXPResponseEncoder.wire(
                    identifier: identifier, requestType: type, object: target, result: .bool(accepted))]
            case .attributes:
                guard let target, let element = state.elements[target.objectID] else {
                    return [AXPResponseEncoder.wire(identifier: identifier, requestType: type, error: 1, object: target)]
                }
                return [
                    AXPResponseEncoder.wire(
                        identifier: identifier, requestType: type, object: target,
                        result: Self.attributes(of: element, pid: target.pid))
                ]
            case .hitTest:
                guard let hitPoint else { return [AXPResponseEncoder.wire(identifier: identifier, requestType: type, error: 1)] }
                state.hitPoints.append(hitPoint)
                let found = state.hit?(hitPoint)
                let object = found.map {
                    AXPTranslationObject(pid: state.owners[$0] ?? pid, objectID: $0, isApplicationElement: false)
                }
                return [
                    AXPResponseEncoder.wire(
                        identifier: identifier, requestType: type, result: object.map { .object($0) } ?? .null)
                ]
            default:
                return [AXPResponseEncoder.wire(identifier: identifier, requestType: type, error: 1)]
            }
        }
    }

    private static func attributes(of element: Element, pid: Int64) -> KeyedArchiveValue {
        func entry(_ attribute: AXPAttribute, _ value: KeyedArchiveValue) -> KeyedArchiveEntry {
            KeyedArchiveEntry(key: .integer(attribute.rawValue), value: value)
        }
        var entries: [KeyedArchiveEntry] = [
            entry(.label, .string(element.label)),
            entry(.identifier, .string(element.identifier)),
            entry(.automationType, .integer(element.automationType)),
            entry(.isElement, .bool(true)),
            entry(.isVisible, .bool(element.isVisible)),
            entry(.value, .string(element.valueProvider?() ?? element.value)),
            entry(.placeholder, .string(element.placeholder)),
            entry(.traits, .integer(Int64(bitPattern: element.traitsProvider?() ?? element.traits))),
            entry(.isEnabled, .bool(element.isEnabled)),
            entry(.isFocused, .bool(element.isFocusedProvider?() ?? element.isFocused)),
            entry(
                .navigationOrder,
                .array(
                    element.children.map {
                        .object(AXPTranslationObject(pid: pid, objectID: $0, isApplicationElement: false))
                    })),
        ]
        if let frame = element.frame {
            entries.append(entry(.frame, .rect(x: frame.0, y: frame.1, width: frame.2, height: frame.3)))
        }
        return .dictionary(entries)
    }
}

// MARK: The fake generation hands out the service and the device tools

extension FakeGeneration: IOSDeviceRemoteAXOpening {
    func openRemoteAX(timeout: Duration) async throws -> any IOSDeviceByteTransport {
        guard let service = attachedRemoteAX else {
            throw IOSDeviceByteTransportFailure.serviceUnavailable("remoteAXService")
        }
        return try await service.openRemoteAX(timeout: timeout)
    }
}

extension FakeGeneration: IOSDeviceServices {
    private func tools() throws -> FakeIOSDeviceServices {
        guard let services = attachedServices else {
            throw IOSDeviceServiceFailure.unsupported("This fake generation has no device tools attached.")
        }
        return services
    }

    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        try await tools().installedApps(includeHidden: includeHidden)
    }

    func launchApp(
        bundleIdentifier: String, arguments: [String], environment: [String: String], terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        try await tools().launchApp(
            bundleIdentifier: bundleIdentifier, arguments: arguments, environment: environment,
            terminateExisting: terminateExisting)
    }

    func runningProcesses() async throws -> [IOSDeviceProcess] { try await tools().runningProcesses() }
    func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess] { try await tools().foregroundProcesses() }

    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        try await tools().signalProcess(pid: pid, signal: signal)
    }

    func uninstallApp(bundleIdentifier: String) async throws {
        try await tools().uninstallApp(bundleIdentifier: bundleIdentifier)
    }

    func installApp(at url: URL) async throws { try await tools().installApp(at: url) }

    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        try await tools().appDetails(bundleIdentifier: bundleIdentifier)
    }

    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        try await tools().appIcon(bundleIdentifier: bundleIdentifier, side: side)
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        try await tools().listFiles(domain: domain, path: path)
    }

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        try await tools().pullFile(domain: domain, path: path, to: destination)
    }
}

extension FakeGeneration: IOSCoreDeviceInvoking {
    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data {
        try await tools().invoke(service: service, feature: feature, action: action, input: input)
    }

    func openChannel(
        service: String,
        feature: String,
        input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        try await tools().openChannel(service: service, feature: feature, input: input, events: events)
    }
}
