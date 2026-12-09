import Foundation

/// The JSON the Rust library answers for the device tools (`trail_idevice_generation_apps_json`, …), decoded.
/// Pure, so it is tested without the library.
public enum IOSDeviceServicesJSON {
    private struct ErrorBody: Decodable {
        let kind: String
        let message: String
        /// `alive` | `lost`: the library's proof of the tunnel after it dropped a service link; absent when
        /// nothing was probed.
        let tunnel: String?
    }

    /// `{"ok":…,"error":…}` plus the operation's own sibling fields.
    private struct Reply<Fields: Decodable>: Decodable {
        enum CodingKeys: String, CodingKey { case ok, error }

        let ok: Bool
        let error: ErrorBody?
        let fields: Fields?

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ok = try container.decode(Bool.self, forKey: .ok)
            error = try container.decodeIfPresent(ErrorBody.self, forKey: .error)
            if ok {
                fields = try Fields(from: decoder)
            } else {
                fields = nil
            }
        }
    }

    private struct NoFields: Decodable {
        init(from decoder: any Decoder) throws {}
    }

    private struct AppsFields: Decodable { let apps: [IOSDeviceInstalledApp] }
    private struct LaunchFields: Decodable { let launch: IOSDeviceLaunchedProcess }
    private struct ProcessesFields: Decodable { let processes: [IOSDeviceProcess] }
    private struct ForegroundFields: Decodable { let processes: [IOSDeviceForegroundProcess] }
    private struct SignalFields: Decodable { let signal: IOSDeviceSignalDelivery }
    private struct EntriesFields: Decodable { let entries: [String] }

    private struct ArchiveFields: Decodable {
        struct Archive: Decodable { let bytes: Int }
        let archive: Archive
    }
    private struct DetailsFields: Decodable { let details: IOSDeviceAppDetails }

    private struct IconFields: Decodable {
        struct Icon: Decodable {
            let pixelWidth: Double
            let pixelHeight: Double
            let isPlaceholder: Bool
        }

        let icon: Icon
    }

    private struct PulledFields: Decodable {
        struct Pulled: Decodable { let bytes: Int }
        let pulled: Pulled
    }

    // MARK: Decoders

    /// An answer with no fields (uninstall, the generic invoke's `ok`, a channel close); throws on `ok: false`.
    public static func decodeAck(_ data: Data) throws {
        _ = try decode(NoFields.self, from: data, what: "acknowledgement")
    }

    public static func decodeApps(_ data: Data) throws -> [IOSDeviceInstalledApp] {
        try decode(AppsFields.self, from: data, what: "app list").apps
    }

    public static func decodeLaunch(_ data: Data) throws -> IOSDeviceLaunchedProcess {
        try decode(LaunchFields.self, from: data, what: "launch").launch
    }

    public static func decodeProcesses(_ data: Data) throws -> [IOSDeviceProcess] {
        try decode(ProcessesFields.self, from: data, what: "process list").processes
    }

    public static func decodeForegroundProcesses(_ data: Data) throws -> [IOSDeviceForegroundProcess] {
        try decode(ForegroundFields.self, from: data, what: "foreground process list").processes
    }

    /// The value of a termination channel's `.element` event (not wrapped in `ok`/`error`).
    public static func decodeTermination(_ data: Data) throws -> IOSDeviceProcessTermination {
        try decodeEventValue(IOSDeviceProcessTermination.self, from: data, what: "process termination")
    }

    /// The value of a notification channel's `.element` event.
    public static func decodeNotification(_ data: Data) throws -> IOSDeviceNotification {
        try decodeEventValue(IOSDeviceNotification.self, from: data, what: "notification")
    }

    private static func decodeEventValue<Value: Decodable>(
        _ type: Value.Type,
        from data: Data,
        what: String
    ) throws -> Value {
        do {
            return try JSONDecoder().decode(Value.self, from: data)
        } catch {
            throw IOSDeviceServiceFailure.other("The \(what) event could not be read.")
        }
    }

    public static func decodeSignal(_ data: Data) throws -> IOSDeviceSignalDelivery {
        try decode(SignalFields.self, from: data, what: "signal").signal
    }

    /// The icon of an answer plus the PNG bytes the library returned beside it; throws when the PNG is missing.
    public static func decodeIcon(_ data: Data, png: Data?) throws -> IOSDeviceAppIcon {
        let icon = try decode(IconFields.self, from: data, what: "icon").icon
        guard let png, !png.isEmpty else {
            throw IOSDeviceServiceFailure.other("The icon reply carried no image.")
        }
        return IOSDeviceAppIcon(
            png: png,
            pixelWidth: icon.pixelWidth,
            pixelHeight: icon.pixelHeight,
            isPlaceholder: icon.isPlaceholder
        )
    }

    public static func decodeDetails(_ data: Data) throws -> IOSDeviceAppDetails {
        try decode(DetailsFields.self, from: data, what: "app details").details
    }

    public static func decodeEntries(_ data: Data) throws -> [String] {
        try decode(EntriesFields.self, from: data, what: "directory list").entries
    }

    /// The size in bytes of a pulled file.
    public static func decodePulled(_ data: Data) throws -> Int {
        try decode(PulledFields.self, from: data, what: "file pull").pulled.bytes
    }

    /// The size in bytes of a written log archive.
    public static func decodeArchive(_ data: Data) throws -> Int {
        try decode(ArchiveFields.self, from: data, what: "log archive").archive.bytes
    }

    private struct ClipboardFields: Decodable { let pasteboard: IOSDeviceClipboardSnapshot }

    private struct ConfigurationFields: Decodable {
        struct Unreadable: Decodable { let kind: String?; let message: String? }

        let settings: [String: JSONValue]
        let unreadable: [String: Unreadable]?
    }

    /// The general pasteboard of a read.
    public static func decodeClipboard(_ data: Data) throws -> IOSDeviceClipboardSnapshot {
        try decode(ClipboardFields.self, from: data, what: "clipboard").pasteboard
    }

    /// The settings of a configuration read. A setting the library names but this version does not know is
    /// dropped (a newer library); a value is kept as JSON text so it can be written back verbatim.
    public static func decodeConfiguration(_ data: Data) throws -> IOSDeviceConfigurationSnapshot {
        let fields = try decode(ConfigurationFields.self, from: data, what: "settings")
        var values: [IOSDeviceConfigurationSetting: String] = [:]
        for (name, value) in fields.settings {
            guard let setting = IOSDeviceConfigurationSetting(rawValue: name) else { continue }
            values[setting] = value.jsonText
        }
        var unreadable: [IOSDeviceConfigurationSetting: String] = [:]
        for (name, reason) in fields.unreadable ?? [:] {
            guard let setting = IOSDeviceConfigurationSetting(rawValue: name) else { continue }
            unreadable[setting] = reason.message ?? reason.kind ?? "unreadable"
        }
        return IOSDeviceConfigurationSnapshot(values: values, unreadable: unreadable)
    }

    /// Any JSON value, re-encoded as text (sorted keys) so a setting's wire value survives a round trip.
    private enum JSONValue: Decodable {
        case null
        case bool(Bool)
        case number(Double)
        case string(String)
        case array([JSONValue])
        case object([String: JSONValue])

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([JSONValue].self) {
                self = .array(value)
            } else {
                self = .object(try container.decode([String: JSONValue].self))
            }
        }

        var foundation: Any {
            switch self {
            case .null: NSNull()
            case let .bool(value): value
            case let .number(value): value
            case let .string(value): value
            case let .array(values): values.map(\.foundation)
            case let .object(values): values.mapValues(\.foundation)
            }
        }

        var jsonText: String {
            let data = try? JSONSerialization.data(
                withJSONObject: foundation,
                options: [.fragmentsAllowed, .sortedKeys]
            )
            return data.flatMap { String(data: $0, encoding: .utf8) } ?? "null"
        }
    }

    /// One event of a channel; `nil` when the text is not an event this version knows.
    public static func decodeChannelEvent(_ data: Data) -> IOSDeviceChannelEvent? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let kind = object["kind"] as? String
        else { return nil }
        switch kind {
        case "element":
            guard let value = object["value"],
                  let element = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            else { return nil }
            return .element(element)
        case "ended":
            guard let error = object["error"] as? [String: Any] else { return .ended(nil) }
            return .ended(failure(
                kind: error["kind"] as? String,
                message: error["message"] as? String,
                tunnel: error["tunnel"] as? String
            ))
        default:
            return nil
        }
    }

    // MARK: Plumbing

    private static func decode<Fields: Decodable>(
        _ type: Fields.Type,
        from data: Data,
        what: String
    ) throws -> Fields {
        let reply: Reply<Fields>
        do {
            reply = try JSONDecoder().decode(Reply<Fields>.self, from: data)
        } catch {
            throw IOSDeviceServiceFailure.other("The \(what) reply could not be read.")
        }
        guard reply.ok else {
            throw failure(kind: reply.error?.kind, message: reply.error?.message, tunnel: reply.error?.tunnel)
        }
        guard let fields = reply.fields else {
            throw IOSDeviceServiceFailure.other("The \(what) reply carried no result.")
        }
        return fields
    }

    /// `tunnel` is the library's proof after it dropped a service link (`"alive"` | `"lost"`); `lost` beats the kind,
    /// anything else (`alive`, absent, unknown text) leaves the kind's own case.
    private static func failure(kind: String?, message: String?, tunnel: String?) -> IOSDeviceServiceFailure {
        let message = message ?? "The physical device did not confirm the operation."
        if tunnel == "lost" { return .tunnelLost(message) }
        switch kind {
        case "unavailable": return .unavailable(message)
        case "refused": return .refused(message)
        case "timeout": return .timeout(message)
        case "backoff": return .backingOff(message)
        case "unsupported": return .unsupported(message)
        case "rejected": return .rejected(message)
        default: return .other(message)
        }
    }
}
