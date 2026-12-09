import Foundation
import MCP
import TrailClient

/// Wi-Fi for physical devices over MCP: "use over Wi-Fi" for a device on a cable (Android or iPhone), pairing
/// without a cable (the QR code comes back as an image, or the code the device shows goes in),
/// connecting at `IP address & Port` and disconnecting. The pairing secret
/// reaches the agent: it works once, for about two minutes, on the local network, and only while the
/// device's "Wireless debugging" screen is open. Nothing else carries it: not the structured
/// output, not the summary, not a log, not the error text.
enum DevicePairingTool {
    private static let maximumWaitSeconds = 120

    static func definitions(
        client: any TrailMCPClient,
        environmentDeviceID: String?,
        includesPairing: Bool = TrailClientFeatures.androidWirelessPairing,
        openDesktopLink: @escaping @Sendable (URL) throws -> Void = { try TrailDesktopLink.open($0) }
    ) -> [TrailMCPToolDefinition] {
        // The `pair` operation of `connect_device`, `get_pairing` and `cancel_pairing` are exposed only
        // while `TrailClientFeatures.androidWirelessPairing` is on (off by default).
        let wifi = wifiDefinition(client: client, environmentDeviceID: environmentDeviceID)
        let address = connectionDefinition(client: client, name: "connect_device", connect: true)
        let pair = pairDefinition(client: client, openDesktopLink: openDesktopLink)
        let pairing: [TrailMCPToolDefinition] = includesPairing
            ? [
                pairingDefinition(client: client, cancel: false),
                pairingDefinition(client: client, cancel: true),
            ]
            : []
        return [connectDefinition(wifi: wifi, address: address, pair: includesPairing ? pair : nil)]
            + pairing
            + [connectionDefinition(client: client, name: "disconnect_device", connect: false)]
    }

    // MARK: Connect (use over Wi-Fi, address or pair)

    /// `connect_device`: the three ways to reach a physical device over Wi-Fi as one tool, by
    /// `operation`. Each operation runs the handler that already validates it.
    private static func connectDefinition(
        wifi: TrailMCPToolDefinition,
        address: TrailMCPToolDefinition,
        pair: TrailMCPToolDefinition?
    ) -> TrailMCPToolDefinition {
        var branches: [(operation: String, definition: TrailMCPToolDefinition)] = [
            ("wifi_on_device", wifi),
            ("address", address),
        ]
        if let pair { branches.append(("pair", pair)) }
        let handlers = branches
        let operations = branches.map(\.operation)
        let pairingText = pair == nil
            ? ""
            : " pair starts pairing a device without a cable (method qr or code) and returns the attempt id: follow it with get_pairing."
        let description =
            "Connects a physical device over Wi-Fi. wifi_on_device switches a USB-connected device to Wi-Fi through its cable (Android: wireless debugging; iPhone/iPad: the network switches), no code to type. address connects a paired Android device at the IP address & port its Wireless debugging screen shows. Failures carry a diagnostic: wireless_needs_cable, wireless_enable_failed, wireless_route_timeout, adb_local_network_denied (macOS Local Network access), device_untrusted, requires_unlock."
            + pairingText
            + " Disconnect with disconnect_device."
        let title = "Connect a device over Wi-Fi"
        let outputs = pair == nil
            ? [connectionOutputSchema]
            : [connectionOutputSchema, pairingOutputSchema]
        return TrailMCPToolDefinition(
            tool: Tool(
                name: "connect_device",
                title: title,
                description: description,
                inputSchema: TrailMCPSchema.rootOneOf(
                    branches.map { operation, definition in
                        operationBranch(operation, from: definition.tool.inputSchema)
                    }
                ),
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: title,
                    destructive: false,
                    idempotent: pair == nil
                ),
                outputSchema: outputs.count == 1
                    ? outputs[0]
                    : TrailMCPSchema.rootAnyOf(outputs.map(withoutDialect))
            ),
            handler: { arguments in
                var arguments = arguments
                guard case .string(let operation)? = arguments.removeValue(forKey: "operation"),
                    let branch = handlers.first(where: { $0.operation == operation })
                else {
                    throw TrailMCPArgumentError(
                        message: "connect_device operation must be one of: \(operations.joined(separator: ", "))."
                    )
                }
                return try await branch.definition.handler(arguments)
            }
        )
    }

    /// `schema` (an object schema) with the `operation` constant added, as one branch of a `oneOf`.
    private static func operationBranch(_ operation: String, from schema: Value) -> Value {
        var properties: [String: Value] = [:]
        var required: [String] = []
        if case .object(let fields) = schema {
            if case .object(let declared)? = fields["properties"] { properties = declared }
            if case .array(let names)? = fields["required"] {
                required = names.compactMap(\.stringValue)
            }
        }
        properties["operation"] = TrailMCPSchema.constantString(operation)
        return TrailMCPSchema.object(properties: properties, required: ["operation"] + required)
    }

    private static func withoutDialect(_ schema: Value) -> Value {
        guard case .object(var fields) = schema else { return schema }
        fields.removeValue(forKey: "$schema")
        return .object(fields)
    }

    // MARK: Use over Wi-Fi

    private static func wifiDefinition(
        client: any TrailMCPClient,
        environmentDeviceID: String?
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "wifi_on_device",
                title: "Use Device over Wi-Fi",
                description: "Switches a USB-connected physical device (Android or iPhone/iPad) to Wi-Fi. Android: turns wireless debugging on through the cable and waits for its network route, with no QR code and no code to type; the setting stays on afterwards; the device then shows one entry with both transports. iPhone/iPad: turns on through the cable the switches that let this Mac reach it over Wi-Fi (Finder's \"Show this iPhone when on Wi-Fi\", Xcode's \"Connect via network\") and returns once they are on; the Wi-Fi route appears when the phone announces itself on the network. Returns the deviceId. Failures carry a diagnostic detail (wireless_needs_cable, wireless_enable_failed, wireless_route_timeout, adb_local_network_denied, device_untrusted, requires_unlock).",
                inputSchema: TrailMCPSchema.rootObject(
                    properties: TrailMCPToolSupport.inputProperties()
                ),
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: "Use Device over Wi-Fi",
                    destructive: false,
                    idempotent: true
                ),
                outputSchema: connectionOutputSchema
            ),
            handler: { arguments in
                let decoded = try TrailMCPArgumentDecoder.decode(
                    DeviceArguments.self,
                    from: arguments,
                    allowedKeys: ["deviceId"]
                )
                let deviceID = try TrailMCPToolSupport.selectedDevice(
                    explicitDeviceID: decoded.deviceID,
                    environmentDeviceID: environmentDeviceID,
                    client: client
                )
                let result = try await client.useDeviceOverWifi(deviceID: deviceID)
                return try TrailMCPResult.success(
                    text: result.deviceID.map { "\($0) is set up for Wi-Fi." } ?? "The device's Wi-Fi is on.",
                    output: ConnectionOutput(result)
                )
            }
        )
    }

    // MARK: Pair

    private static func pairDefinition(
        client: any TrailMCPClient,
        openDesktopLink: @escaping @Sendable (URL) throws -> Void
    ) -> TrailMCPToolDefinition {
        TrailMCPToolDefinition(
            tool: Tool(
                name: "pair_device",
                title: "Pair Device over Wi-Fi",
                description: "Starts pairing a physical Android device over Wi-Fi without a cable. Returns at once with the attempt id. method qr: the result carries the QR code as an image; show it to the user, who scans it on the device (Developer options > Wireless debugging > Pair device with QR code). method code: pass the 6-digit code the device shows (Pair device with pairing code) and, when known, its pairing address ip:port; without an address Trail looks for the device on the network. Then call get_pairing with the id to wait for the result. display desktop shows it in Trail Desktop instead (no image comes back; ask the user to scan it there). The QR image and the code are one-time secrets valid for about two minutes on the local network: never repeat, store or log them.",
                inputSchema: pairInputSchema,
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: "Pair Device over Wi-Fi",
                    destructive: false,
                    idempotent: false
                ),
                outputSchema: pairingOutputSchema
            ),
            handler: { arguments in
                let decoded = try TrailMCPArgumentDecoder.decode(
                    PairArguments.self,
                    from: arguments,
                    allowedKeys: ["method", "code", "address", "display"]
                )
                switch decoded.method {
                case .qr:
                    guard decoded.code == nil, decoded.address == nil else {
                        throw TrailMCPArgumentError(message: "A QR pairing takes no code and no address.")
                    }
                case .code:
                    guard decoded.display == nil else {
                        throw TrailMCPArgumentError(
                            message: "display applies to a QR pairing, not to pairing by code."
                        )
                    }
                    guard let code = decoded.code, !code.isEmpty else {
                        throw TrailMCPArgumentError(message: "A code pairing needs the code the device shows.")
                    }
                    guard code.utf8.count == 6, code.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
                        throw TrailMCPArgumentError(message: "The pairing code is 6 digits.")
                    }
                }
                let ticket = try await client.startPhysicalDevicePairing(
                    platform: .android,
                    method: decoded.method,
                    code: decoded.code,
                    address: decoded.address
                )
                let onDesktop = decoded.method == .qr && decoded.display == .desktop
                let output = try TrailMCPResult.isoDated(
                    PairingOutput(
                        ticket.pairing,
                        metadata: ticket.metadata,
                        qrCode: decoded.method == .qr && !onDesktop,
                        qrOnDesktop: onDesktop
                    )
                )
                let text = summary(ticket.pairing)
                guard decoded.method == .qr else {
                    return try TrailMCPResult.success(text: text, output: output)
                }
                if onDesktop {
                    do {
                        // The link holds only the attempt id; the Desktop reads the QR from the daemon.
                        try openDesktopLink(TrailDesktopLink.pairing(id: ticket.pairing.id))
                    } catch {
                        _ = try? await client.cancelPhysicalDevicePairing(id: ticket.pairing.id)
                        throw error
                    }
                    return try TrailMCPResult.success(
                        text: text + " The QR code is shown in Trail Desktop; ask the user to scan it, then call get_pairing with this id.",
                        output: output
                    )
                }
                guard let payload = ticket.qrPayload else {
                    throw TrailClientError(
                        code: .internal,
                        message: "The daemon returned no QR code for the pairing."
                    )
                }
                let png = try PhysicalDevicePairingQRCode(payload: payload).pngData()
                return try TrailMCPResult.image(
                    text: text,
                    data: png,
                    mimeType: "image/png",
                    output: output
                )
            }
        )
    }

    // MARK: Pairing (wait or cancel)

    private static func pairingDefinition(
        client: any TrailMCPClient,
        cancel: Bool
    ) -> TrailMCPToolDefinition {
        let title = cancel ? "Cancel a pairing" : "Get a pairing"
        return TrailMCPToolDefinition(
            tool: Tool(
                name: cancel ? "cancel_pairing" : "get_pairing",
                title: title,
                description: cancel
                    ? "Ends a Wi-Fi pairing attempt that is still waiting (started by connect_device operation pair). Never carries the QR code or the pairing code."
                    : "Reads a Wi-Fi pairing attempt started by connect_device operation pair and, with waitSeconds, waits up to that long (0 to 120) for it to end. State waitingForScan or discovering: still waiting. Terminal states: connected (deviceId), pairedNotConnected (paired, but the device announced no route: call connect_device with operation address and the IP address & port of its Wireless debugging screen), failed or expired (the diagnostic says why), cancelled. Cancel one with cancel_pairing. Never carries the QR code or the pairing code.",
                inputSchema: pairingInputSchema(cancel: cancel),
                annotations: cancel
                    ? TrailMCPToolSupport.mutatingAnnotations(
                        title: title,
                        destructive: false,
                        idempotent: true
                    )
                    : TrailMCPToolSupport.readOnlyAnnotations(title: title),
                outputSchema: pairingOutputSchema
            ),
            handler: { arguments in
                var arguments = arguments
                if cancel { arguments["cancel"] = .bool(true) }
                let decoded = try TrailMCPArgumentDecoder.decode(
                    PairingArguments.self,
                    from: arguments,
                    // `cancel` is set by this tool itself; the published schema does not carry it.
                    allowedKeys: cancel ? ["id", "cancel"] : ["id", "waitSeconds"]
                )
                guard !decoded.id.isEmpty else {
                    throw TrailMCPArgumentError(message: "id must not be empty.")
                }
                if decoded.cancel == true {
                    guard (decoded.waitSeconds ?? 0) == 0 else {
                        throw TrailMCPArgumentError(message: "cancel cannot be combined with waitSeconds.")
                    }
                    let pairing = try await client.cancelPhysicalDevicePairing(id: decoded.id)
                    return try TrailMCPResult.success(
                        text: summary(pairing),
                        output: TrailMCPResult.isoDated(
                            PairingOutput(pairing, metadata: nil, qrCode: nil)
                        )
                    )
                }
                let waitSeconds = decoded.waitSeconds ?? 0
                guard (0...maximumWaitSeconds).contains(waitSeconds) else {
                    throw TrailMCPArgumentError(message: "waitSeconds must be 0 to \(maximumWaitSeconds).")
                }
                // The ticket also carries the QR payload while the scan is awaited; only the
                // attempt's state crosses to the agent.
                let ticket = try await client.physicalDevicePairing(id: decoded.id)
                var pairing = ticket.pairing
                var timedOut = false
                if waitSeconds > 0, !pairing.state.isTerminal {
                    let waited = try await waitForTerminal(
                        id: decoded.id,
                        initial: pairing,
                        stream: client.observeDevicePairings(),
                        timeout: .seconds(waitSeconds)
                    )
                    pairing = waited.pairing
                    timedOut = waited.timedOut
                }
                return try TrailMCPResult.success(
                    text: summary(pairing) + (timedOut ? " Still waiting." : ""),
                    output: TrailMCPResult.isoDated(
                        PairingOutput(
                            pairing,
                            metadata: ticket.metadata,
                            qrCode: nil,
                            timedOut: timedOut ? true : nil
                        )
                    )
                )
            }
        )
    }

    /// Follows the `devicePairings` topic until the attempt is terminal or `timeout` passes: push
    /// from the daemon, no poll.
    static func waitForTerminal(
        id: String,
        initial: PhysicalDevicePairing,
        stream: AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error>,
        timeout: Duration
    ) async throws -> (pairing: PhysicalDevicePairing, timedOut: Bool) {
        let latest = LatestPairing(initial)
        let reachedTerminal = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                for try await observed in stream {
                    // Stale, current, dropped and resynchronized carry no state: the client
                    // reconnects by itself and the next value is the truth.
                    guard case let .value(list, _) = observed,
                        let pairing = list.pairings.first(where: { $0.id == id })
                    else { continue }
                    await latest.set(pairing)
                    if pairing.state.isTerminal { return true }
                }
                throw TrailClientError(
                    code: .daemonUnavailable,
                    message: "The observation ended before the pairing finished.",
                    retryable: true
                )
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return false
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw TrailClientError(code: .internal, message: "The pairing wait produced no result.")
            }
            return first
        }
        return (await latest.value, !reachedTerminal)
    }

    private actor LatestPairing {
        private(set) var value: PhysicalDevicePairing

        init(_ pairing: PhysicalDevicePairing) {
            value = pairing
        }

        func set(_ pairing: PhysicalDevicePairing) {
            value = pairing
        }
    }

    // MARK: Connect and disconnect

    private static func connectionDefinition(
        client: any TrailMCPClient,
        name: String,
        connect: Bool
    ) -> TrailMCPToolDefinition {
        let title = connect ? "Connect Device over Wi-Fi" : "Disconnect Device from Wi-Fi"
        let description =
            connect
            ? "Connects a paired physical Android device over Wi-Fi. Give the IP address & port its Wireless debugging screen shows (ipv4:port or [ipv6]:port; the port changes every time wireless debugging is turned on). Returns the deviceId once its route is up. Use it after get_pairing ends pairedNotConnected. If macOS refuses (diagnostic adb_local_network_denied), Trail needs Local Network access."
            : "Drops a physical Android device's Wi-Fi route at ipv4:port or [ipv6]:port, or give deviceId to drop every Wi-Fi route of a device. Give exactly one of address or deviceId. The device stays paired and a USB route stays; connect again with connect_device."
        return TrailMCPToolDefinition(
            tool: Tool(
                name: name,
                title: title,
                description: description,
                inputSchema: connect
                    ? TrailMCPSchema.rootObject(
                        properties: [
                            "address": TrailMCPSchema.string(
                                description: "ipv4:port or [ipv6]:port.",
                                maximumLength: 64
                            )
                        ],
                        required: ["address"]
                    )
                    : TrailMCPSchema.rootObject(
                        properties: [
                            "address": TrailMCPSchema.string(
                                description: "ipv4:port or [ipv6]:port of the route to drop. Exactly one of address or deviceId.",
                                maximumLength: 64
                            ),
                            "deviceId": TrailMCPSchema.string(
                                description: "Device ID, short reference or exact name: drops every Wi-Fi route of that device. Exactly one of address or deviceId.",
                                maximumLength: 256
                            ),
                        ]
                    ),
                annotations: TrailMCPToolSupport.mutatingAnnotations(
                    title: title,
                    // Disconnecting drops the route other clients use; connecting only adds one.
                    destructive: !connect,
                    idempotent: true
                ),
                outputSchema: connectionOutputSchema
            ),
            handler: { arguments in
                if !connect {
                    let decoded = try TrailMCPArgumentDecoder.decode(
                        DisconnectArguments.self,
                        from: arguments,
                        allowedKeys: ["address", "deviceId"]
                    )
                    guard (decoded.address == nil) != (decoded.deviceID == nil) else {
                        throw TrailMCPArgumentError(message: "Give exactly one of address or deviceId.")
                    }
                    if let deviceID = decoded.deviceID {
                        guard !deviceID.isEmpty else {
                            throw TrailMCPArgumentError(message: "deviceId must not be empty.")
                        }
                        let result = try await client.disconnectDeviceWifi(deviceID: deviceID)
                        return try TrailMCPResult.success(
                            text: "Wi-Fi of \(result.deviceID ?? deviceID) disconnected.",
                            output: ConnectionOutput(result)
                        )
                    }
                    guard let address = decoded.address, !address.isEmpty else {
                        throw TrailMCPArgumentError(message: "address must not be empty.")
                    }
                    let result = try await client.disconnectPhysicalDevice(platform: .android, address: address)
                    return try TrailMCPResult.success(text: "Wi-Fi route dropped.", output: ConnectionOutput(result))
                }
                let decoded = try TrailMCPArgumentDecoder.decode(
                    AddressArguments.self,
                    from: arguments,
                    allowedKeys: ["address"]
                )
                guard !decoded.address.isEmpty else {
                    throw TrailMCPArgumentError(message: "address must not be empty.")
                }
                let result = try await client.connectPhysicalDevice(platform: .android, address: decoded.address)
                return try TrailMCPResult.success(
                    text: result.deviceID.map { "\($0) is connected over Wi-Fi." } ?? "Connected over Wi-Fi.",
                    output: ConnectionOutput(result)
                )
            }
        )
    }

    // MARK: Shapes

    private static func summary(_ pairing: PhysicalDevicePairing) -> String {
        switch pairing.state {
        case .waitingForScan:
            "Pairing \(pairing.id) waits for the QR code to be scanned."
        case .discovering:
            "Pairing \(pairing.id) is looking for the device on the network."
        case .pairing, .paired, .connecting:
            "Pairing \(pairing.id) is \(pairing.state.rawValue)."
        case .connected:
            "Pairing \(pairing.id) connected\(pairing.deviceID.map { " " + $0 } ?? "")."
        case .pairedNotConnected:
            "Pairing \(pairing.id) paired the device but it announced no route: connect it at its IP address & port."
        case .failed, .expired:
            "Pairing \(pairing.id) \(pairing.state.rawValue)\(pairing.diagnostic.map { " [\($0.code)]" } ?? "")."
        case .cancelled:
            "Pairing \(pairing.id) was cancelled."
        }
    }

    /// What the agent does next, by state; fixed text, never anything the device or the user sent.
    private static func nextStep(for pairing: PhysicalDevicePairing, qrCode: Bool?, qrOnDesktop: Bool = false) -> String? {
        switch pairing.state {
        case .waitingForScan:
            if qrOnDesktop {
                return "The QR code is shown in Trail Desktop; ask the user to scan it, then call get_pairing with this id and waitSeconds."
            }
            return qrCode == true
                ? "Show the QR image to the user: on the device, Developer options > Wireless debugging > Pair device with QR code. Then call get_pairing with this id and waitSeconds."
                : "Waiting for the user to scan the QR code; call get_pairing with waitSeconds."
        case .discovering, .pairing, .paired, .connecting:
            return "Call get_pairing with this id and waitSeconds to wait for the result."
        case .pairedNotConnected:
            return "Paired. Read the IP address & port on the device's Wireless debugging screen and call connect_device (operation address) with it."
        case .connected, .failed, .cancelled, .expired:
            return nil
        }
    }

    private struct DeviceArguments: Decodable, Sendable {
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case deviceID = "deviceId"
        }
    }

    private struct PairArguments: Decodable, Sendable {
        let method: PhysicalDevicePairingMethod
        let code: String?
        let address: String?
        let display: PairDisplay?
    }

    private enum PairDisplay: String, Decodable, Sendable, CaseIterable {
        case image
        case desktop
    }

    private struct PairingArguments: Decodable, Sendable {
        let id: String
        let waitSeconds: Int?
        let cancel: Bool?
    }

    private struct AddressArguments: Decodable, Sendable {
        let address: String
    }

    private struct DisconnectArguments: Decodable, Sendable {
        let address: String?
        let deviceID: String?

        private enum CodingKeys: String, CodingKey {
            case address
            case deviceID = "deviceId"
        }
    }

    /// The attempt as the agent reads it. Deliberately built field by field: it has no place for the
    /// QR payload or the code.
    private struct PairingOutput: Encodable, Sendable {
        struct Attempt: Encodable, Sendable {
            let id: String
            let platform: DevicePlatform
            let method: PhysicalDevicePairingMethod
            let state: PhysicalDevicePairingState
            let deviceId: String?
            let diagnostic: SafeDiagnostic?
            let startedAt: Date
            let expiresAt: Date
        }

        let pairing: Attempt
        let terminal: Bool
        let qrCodeShown: Bool?
        let nextStep: String?
        let timedOut: Bool?
        let metadata: ResponseMetadata?

        init(
            _ pairing: PhysicalDevicePairing,
            metadata: ResponseMetadata?,
            qrCode: Bool?,
            qrOnDesktop: Bool = false,
            timedOut: Bool? = nil
        ) {
            self.pairing = Attempt(
                id: pairing.id,
                platform: pairing.platform,
                method: pairing.method,
                state: pairing.state,
                deviceId: pairing.deviceID,
                diagnostic: pairing.diagnostic,
                startedAt: pairing.startedAt,
                expiresAt: pairing.expiresAt
            )
            terminal = pairing.state.isTerminal
            qrCodeShown = qrCode == true ? true : nil
            nextStep = DevicePairingTool.nextStep(for: pairing, qrCode: qrCode, qrOnDesktop: qrOnDesktop)
            self.timedOut = timedOut
            self.metadata = metadata
        }
    }

    private struct ConnectionOutput: Codable, Sendable {
        let deviceId: String?
        let metadata: ResponseMetadata

        init(_ result: PhysicalDeviceConnectionResult) {
            deviceId = result.deviceID
            metadata = result.metadata
        }
    }

    // MARK: Schemas

    private static var pairInputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "method": TrailMCPSchema.string(
                    description: "qr: Trail returns a QR code image to scan. code: the device's own 6-digit pairing code.",
                    enum: PhysicalDevicePairingMethod.allCases.map(\.rawValue)
                ),
                "code": TrailMCPSchema.string(
                    description: "method code only: the 6 digits the device shows. A one-time secret.",
                    maximumLength: 6
                ),
                "address": TrailMCPSchema.string(
                    description: "method code only: the pairing ip:port the device shows. Optional.",
                    maximumLength: 64
                ),
                "display": TrailMCPSchema.string(
                    description: "method qr only. image (default): the QR code comes back as an image. desktop: Trail opens it in Trail Desktop and returns no image.",
                    enum: PairDisplay.allCases.map(\.rawValue)
                ),
            ],
            required: ["method"]
        )
    }

    private static func pairingInputSchema(cancel: Bool) -> Value {
        let id = TrailMCPSchema.string(description: "The attempt id connect_device (operation pair) returned.")
        guard !cancel else {
            return TrailMCPSchema.rootObject(properties: ["id": id], required: ["id"])
        }
        return TrailMCPSchema.rootObject(
            properties: [
                "id": id,
                "waitSeconds": TrailMCPSchema.integer(minimum: 0, maximum: maximumWaitSeconds),
            ],
            required: ["id"]
        )
    }

    private static var pairingOutputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "pairing": TrailMCPSchema.object(
                    properties: [
                        "id": TrailMCPSchema.string(),
                        "platform": TrailMCPSchema.string(enum: DevicePlatform.allCases.map(\.rawValue)),
                        "method": TrailMCPSchema.string(enum: PhysicalDevicePairingMethod.allCases.map(\.rawValue)),
                        "state": TrailMCPSchema.string(
                            enum: PhysicalDevicePairingState.allCases.map(\.rawValue)
                        ),
                        "deviceId": TrailMCPSchema.string(),
                        "diagnostic": TrailMCPCommonSchemas.safeDiagnostic,
                        "startedAt": TrailMCPSchema.string(),
                        "expiresAt": TrailMCPSchema.string(),
                    ],
                    required: ["id", "platform", "method", "state", "startedAt", "expiresAt"]
                ),
                "terminal": TrailMCPSchema.boolean(),
                "qrCodeShown": TrailMCPSchema.boolean(
                    description: "true when the result carries the QR code as an image."
                ),
                "nextStep": TrailMCPSchema.string(),
                "timedOut": TrailMCPSchema.boolean(
                    description: "true when waitSeconds passed before the attempt ended."
                ),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["pairing", "terminal"]
        )
    }

    private static var connectionOutputSchema: Value {
        TrailMCPSchema.rootObject(
            properties: [
                "deviceId": TrailMCPSchema.string(),
                "metadata": TrailMCPCommonSchemas.responseMetadata,
            ],
            required: ["metadata"]
        )
    }
}
