import Foundation
import TrailRuntime
import XPC

/// The installed CoreDevice framework version, which every action request declares.
///
/// The guest's DDI providers compare it with their own; a request without it is refused.
struct IOSCoreDeviceVersion: Sendable, Equatable {
    static let frameworkPath = "/Library/Developer/PrivateFrameworks/CoreDevice.framework"

    let string: String
    let components: [UInt64]

    /// Parses a dotted version such as `651.13.4`; every component must be an unsigned integer.
    init(_ string: String) throws {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        let components = parts.compactMap { UInt64($0) }
        guard !components.isEmpty, components.count == parts.count else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The installed CoreDevice framework reports an unreadable version.",
                details: [.init(key: "version", value: string)]
            )
        }
        self.string = string
        self.components = components
    }

    static func installed() throws -> IOSCoreDeviceVersion {
        guard let version = Bundle(path: frameworkPath)?
            .object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The CoreDevice framework is not installed on this Mac."
            )
        }
        return try IOSCoreDeviceVersion(version)
    }

    var xpcValue: xpc_object_t {
        let components = xpc_array_create(nil, 0)
        for component in self.components {
            xpc_array_set_uint64(components, XPC_ARRAY_APPEND, component)
        }
        let value = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(value, "components", components)
        xpc_dictionary_set_int64(value, "originalComponentsCount", Int64(self.components.count))
        xpc_dictionary_set_string(value, "stringValue", string)
        return value
    }
}

/// The CoreDevice DDI action envelope shared by every simulator feature service
/// (`getdisplayinfo`, `displayinfoupdates`, `monitormotion`), and the reply around its output.
///
/// Shapes derived from idb's `FBSimulatorControl/CoreDevice/CoreDeviceEnvelope.swift` and
/// `CoreDeviceSession.swift` (MIT, Meta), confirmed against Xcode 27.2.
enum IOSCoreDeviceWire {
    static let protocolVersion: Int64 = 1
    /// Set on the acknowledgement of a pushed event; `true` asks the provider to end the stream.
    static let cancellationKey = "CoreDevice.XPCMessageKey.cancellationRequested"
    static let sideChannelKey = "XPCSideChannel.uniqueIdentifier"
    static let sideChannelStatusKey = "CoreDevice.XPCMessageKey.sideChannelStatus"

    static func request(
        action: String,
        deviceIdentifier: String,
        version: IOSCoreDeviceVersion,
        input: xpc_object_t = xpc_dictionary_create(nil, nil, 0),
        invocationIdentifier: UUID = UUID()
    ) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "CoreDevice.actionIdentifier", action)
        xpc_dictionary_set_string(message, "CoreDevice.deviceIdentifier", deviceIdentifier)
        xpc_dictionary_set_string(message, "CoreDevice.invocationIdentifier", invocationIdentifier.uuidString)
        xpc_dictionary_set_int64(message, "CoreDevice.CoreDeviceDDIProtocolVersion", protocolVersion)
        xpc_dictionary_set_value(message, "CoreDevice.coreDeviceVersion", version.xpcValue)
        xpc_dictionary_set_value(message, "CoreDevice.input", input)
        return message
    }

    /// The input of a streaming action: the action's own input and the side channel the provider
    /// tags every pushed event with.
    static func streamInput(
        sideChannel: UUID,
        actualInput: xpc_object_t = xpc_dictionary_create(nil, nil, 0)
    ) -> xpc_object_t {
        var bytes = sideChannel.uuid
        let proxy = xpc_dictionary_create(nil, nil, 0)
        withUnsafeBytes(of: &bytes) { buffer in
            xpc_dictionary_set_uuid(proxy, "sideChannel", buffer.bindMemory(to: UInt8.self).baseAddress!)
        }
        let input = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(input, "actualInput", actualInput)
        xpc_dictionary_set_value(input, "streamProxy", proxy)
        return input
    }

    /// The feature's output from a reply. A provider error wins over any output beside it.
    static func output(of reply: xpc_object_t, action: String) throws -> IOSXPCDictionary {
        let reply = try IOSXPCDictionary(reply, path: "reply")
        if let error = reply.optionalValue("CoreDevice.error") {
            throw providerError(error, action: action)
        }
        return try reply.dictionary("CoreDevice.output")
    }

    /// Checks a reply whose output the caller does not read, such as a stream's final reply.
    static func validate(_ reply: xpc_object_t, action: String) throws {
        let reply = try IOSXPCDictionary(reply, path: "reply")
        if let error = reply.optionalValue("CoreDevice.error") {
            throw providerError(error, action: action)
        }
    }

    /// The elements of one pushed stream event, after checking it belongs to `sideChannel`.
    static func pushedElements(of event: xpc_object_t, sideChannel: UUID) throws -> [xpc_object_t] {
        let event = try IOSXPCDictionary(event, path: "event")
        let channel = try event.string(sideChannelKey)
        guard UUID(uuidString: channel) == sideChannel else {
            throw IOSXPCDictionary.malformed("event.\(sideChannelKey)", "belongs to another side channel")
        }
        return try event.dictionary(sideChannelStatusKey).dictionary("pushing").array("elements")
    }

    private static func providerError(_ error: xpc_object_t, action: String) -> TrailError {
        let fields = try? IOSXPCDictionary(error, path: "CoreDevice.error")
        let domain = fields.flatMap { try? $0.string("domain") } ?? "unknown"
        let code = fields.flatMap { try? $0.integer("code") }.map(String.init) ?? "unknown"
        IOSSimulatorLog.runtime.debug(
            "CoreDevice action failed action=\(action, privacy: .private) domain=\(domain, privacy: .private) code=\(code, privacy: .private)"
        )
        return TrailError(
            code: .deviceNotReady,
            message: "The iOS Simulator CoreDevice service refused the request.",
            retryable: true,
            details: [
                .init(key: "action", value: action),
                .init(key: "domain", value: domain),
                .init(key: "code", value: code),
            ]
        )
    }
}

/// Typed, validating reads of one XPC dictionary. Every failure names the field path, so a reply
/// the protocol does not describe surfaces as one `protocolMismatch` error rather than a crash or
/// a silently defaulted value.
struct IOSXPCDictionary: @unchecked Sendable {
    // SAFETY: XPC objects are immutable once received; this type never mutates `object`.
    let object: xpc_object_t
    let path: String

    init(_ object: xpc_object_t, path: String) throws {
        guard xpc_get_type(object) == XPC_TYPE_DICTIONARY else {
            throw Self.malformed(path, "is not a dictionary")
        }
        self.object = object
        self.path = path
    }

    func optionalValue(_ key: String) -> xpc_object_t? {
        xpc_dictionary_get_value(object, key)
    }

    func value(_ key: String) throws -> xpc_object_t {
        guard let value = xpc_dictionary_get_value(object, key) else {
            throw Self.malformed(field(key), "is missing")
        }
        return value
    }

    func dictionary(_ key: String) throws -> IOSXPCDictionary {
        try IOSXPCDictionary(value(key), path: field(key))
    }

    func array(_ key: String) throws -> [xpc_object_t] {
        let value = try value(key)
        guard xpc_get_type(value) == XPC_TYPE_ARRAY else { throw Self.malformed(field(key), "is not an array") }
        return (0 ..< xpc_array_get_count(value)).map { xpc_array_get_value(value, $0) }
    }

    func string(_ key: String) throws -> String {
        let value = try value(key)
        guard xpc_get_type(value) == XPC_TYPE_STRING, let pointer = xpc_string_get_string_ptr(value) else {
            throw Self.malformed(field(key), "is not a string")
        }
        return String(cString: pointer)
    }

    func optionalString(_ key: String) throws -> String? {
        guard optionalValue(key) != nil else { return nil }
        return try string(key)
    }

    func bool(_ key: String) throws -> Bool {
        let value = try value(key)
        guard xpc_get_type(value) == XPC_TYPE_BOOL else { throw Self.malformed(field(key), "is not a boolean") }
        return xpc_bool_get_value(value)
    }

    func optionalBool(_ key: String) throws -> Bool? {
        guard optionalValue(key) != nil else { return nil }
        return try bool(key)
    }

    /// Signed or unsigned XPC integers, which providers use interchangeably for counts and ids.
    func integer(_ key: String) throws -> Int64 {
        try Self.integer(value(key), path: field(key))
    }

    func optionalInteger(_ key: String) throws -> Int64? {
        guard optionalValue(key) != nil else { return nil }
        return try integer(key)
    }

    func double(_ key: String) throws -> Double {
        try Self.double(value(key), path: field(key))
    }

    static func integer(_ value: xpc_object_t, path: String) throws -> Int64 {
        let type = xpc_get_type(value)
        if type == XPC_TYPE_INT64 { return xpc_int64_get_value(value) }
        if type == XPC_TYPE_UINT64, let fitting = Int64(exactly: xpc_uint64_get_value(value)) { return fitting }
        throw malformed(path, "is not an integer")
    }

    /// A finite number; integers are accepted because a provider may encode a whole value as one.
    static func double(_ value: xpc_object_t, path: String) throws -> Double {
        let type = xpc_get_type(value)
        let number: Double
        if type == XPC_TYPE_DOUBLE {
            number = xpc_double_get_value(value)
        } else if type == XPC_TYPE_INT64 || type == XPC_TYPE_UINT64 {
            number = Double(try integer(value, path: path))
        } else {
            throw malformed(path, "is not a number")
        }
        guard number.isFinite else { throw malformed(path, "is not finite") }
        return number
    }

    private func field(_ key: String) -> String {
        "\(path).\(key)"
    }

    static func malformed(_ path: String, _ problem: String) -> TrailError {
        TrailError(
            code: .protocolMismatch,
            message: "The iOS Simulator CoreDevice service sent a reply Trail does not understand.",
            details: [
                .init(key: "field", value: path),
                .init(key: "problem", value: problem),
            ]
        )
    }
}
