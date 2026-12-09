import Foundation

/// The configuration-service actions the typed settings read does not carry (generic CoreDevice
/// invoke): the Increase Contrast getter and the VoiceOver getter/setter. Formats proven on an iPhone:
/// each action takes and answers a plist whose single key holds `{enabled: Bool}`.
///
/// Reached through `IOSCoreDeviceInvoking`: a connection whose `IOSDeviceServices` does not offer it (a test fake of
/// apps only) answers `.unsupported`. Every failure is an `IOSDeviceServiceFailure`.
public enum IOSDeviceConfigurationActions {
    static let actionPrefix = "com.apple.coredevice.action."

    /// One action of the configuration service: its name, and the key of its plist.
    struct Action: Sendable, Hashable {
        let name: String
        let key: String

        static let getIncreaseContrast = Action(name: "getdeviceincreasecontrast", key: "increaseContrast")
        static let setIncreaseContrast = Action(name: "setdeviceincreasecontrast", key: "increaseContrast")
        static let getVoiceOver = Action(name: "getvoiceover", key: "voiceOverConfiguration")
        static let setVoiceOver = Action(name: "setvoiceover", key: "voiceOverConfiguration")

        var identifier: String { IOSDeviceConfigurationActions.actionPrefix + name }
    }

    public static func increaseContrast(_ services: any IOSDeviceServices) async throws -> Bool {
        try await read(.getIncreaseContrast, services)
    }

    public static func setIncreaseContrast(_ enabled: Bool, _ services: any IOSDeviceServices) async throws {
        try await write(.setIncreaseContrast, enabled, services)
    }

    public static func voiceOverEnabled(_ services: any IOSDeviceServices) async throws -> Bool {
        try await read(.getVoiceOver, services)
    }

    public static func setVoiceOver(_ enabled: Bool, _ services: any IOSDeviceServices) async throws {
        try await write(.setVoiceOver, enabled, services)
    }

    // MARK: Plumbing

    private static func invoker(_ services: any IOSDeviceServices) throws -> any IOSCoreDeviceInvoking {
        guard let invoker = IOSDeviceSharedReads.base(of: services) as? any IOSCoreDeviceInvoking else {
            throw IOSDeviceServiceFailure.unsupported("This device connection has no generic CoreDevice invoke.")
        }
        return invoker
    }

    private static func read(_ action: Action, _ services: any IOSDeviceServices) async throws -> Bool {
        let answer = try await invoker(services).invoke(
            service: IOSDeviceServiceName.configuration,
            feature: nil,
            action: action.identifier,
            input: try encode([:])
        )
        return try decodeEnabled(answer, key: action.key)
    }

    private static func write(_ action: Action, _ enabled: Bool, _ services: any IOSDeviceServices) async throws {
        _ = try await invoker(services).invoke(
            service: IOSDeviceServiceName.configuration,
            feature: nil,
            action: action.identifier,
            input: try encode([action.key: ["enabled": enabled]])
        )
    }

    static func encode(_ value: [String: Any]) throws -> Data {
        do {
            return try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
        } catch {
            throw IOSDeviceServiceFailure.rejected("The configuration request could not be encoded.")
        }
    }

    static func decodeEnabled(_ data: Data, key: String) throws -> Bool {
        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw IOSDeviceServiceFailure.other("The configuration answer could not be read.")
        }
        guard let root = object as? [String: Any],
              let inner = root[key] as? [String: Any],
              let enabled = inner["enabled"] as? Bool
        else {
            throw IOSDeviceServiceFailure.other("The configuration answer has an unexpected shape.")
        }
        return enabled
    }
}
