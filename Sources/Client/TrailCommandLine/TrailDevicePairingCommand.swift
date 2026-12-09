import ArgumentParser
import Foundation
import Synchronization
import TrailClient

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Wi-Fi for physical devices (`wifi` also for iPhones; pairing and connecting are Android): `trail devices wifi`, `pair`, `pairing`, `connect` and
/// `disconnect`, the same operations as the MCP tools `connect_device` (operations `wifi_on_device`, `address`, `pair`),
/// `get_pairing`, `cancel_pairing` and `disconnect_device` and the Desktop's
/// "Use over Wi-Fi" and pairing sheet.
///
/// The pairing secret (the QR payload, the code the device shows) is handled like a password: the QR
/// is drawn only on a terminal, the code is read without echo or from stdin and never from an
/// argument, and no `--json` result carries either.
struct TrailCommandDevicePairingEnvironment: Sendable {
    let start: @Sendable (PhysicalDevicePairingMethod, String?, String?) async throws -> PhysicalDevicePairingTicket
    let read: @Sendable (String) async throws -> PhysicalDevicePairingTicket
    let cancel: @Sendable (String) async throws -> PhysicalDevicePairing
    let connect: @Sendable (String) async throws -> PhysicalDeviceConnectionResult
    let disconnect: @Sendable (String) async throws -> PhysicalDeviceConnectionResult
    let disconnectDevice: @Sendable (String) async throws -> PhysicalDeviceConnectionResult
    let useOverWifi: @Sendable (String) async throws -> PhysicalDeviceConnectionResult
    let observe: @Sendable () -> AsyncThrowingStream<TrailObserved<PhysicalDevicePairingList>, any Error>
    /// Reads one line from the terminal without echoing it; nil when none could be read.
    let readSecret: @Sendable (String) throws -> String?
    let standardInputIsTTY: Bool
    let standardOutputIsTTY: Bool
    /// Opens a `trail://` link (macOS `open`); tests inject a fake.
    var openDesktopLink: @Sendable (URL) throws -> Void = { try TrailDesktopLink.open($0) }
    /// `trail doctor --fix adb-server --confirm`.
    var restartADBServer: @Sendable () async throws -> Void = { try Self.refuse() }

    static let unavailable = Self(
        start: { _, _, _ in try refuse() },
        read: { _ in try refuse() },
        cancel: { _ in try refuse() },
        connect: { _ in try refuse() },
        disconnect: { _ in try refuse() },
        disconnectDevice: { _ in try refuse() },
        useOverWifi: { _ in try refuse() },
        observe: {
            AsyncThrowingStream { $0.finish(throwing: unavailableError()) }
        },
        readSecret: { _ in nil },
        standardInputIsTTY: false,
        standardOutputIsTTY: false
    )

    static func live(client: TrailClient) -> Self {
        Self(
            start: { method, code, address in
                try await client.startPhysicalDevicePairing(method: method, code: code, address: address)
            },
            read: { try await client.physicalDevicePairing(id: $0) },
            cancel: { try await client.cancelPhysicalDevicePairing(id: $0) },
            connect: { try await client.connectPhysicalDevice(address: $0) },
            disconnect: { try await client.disconnectPhysicalDevice(address: $0) },
            disconnectDevice: { try await client.disconnectDeviceWifi(deviceID: $0) },
            useOverWifi: { try await client.useDeviceOverWifi(deviceID: $0) },
            observe: { client.observe(TrailObservationTopic<PhysicalDevicePairingList>.devicePairings) },
            readSecret: { try TrailTerminal.readSecretWithoutEcho(prompt: $0) },
            standardInputIsTTY: TrailTerminal.standardInputIsTTY,
            standardOutputIsTTY: TrailTerminal.standardOutputIsTTY,
            restartADBServer: { try await client.restartADBServer() }
        )
    }

    private static func unavailableError() -> TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "Wi-Fi pairing and connection are unavailable.")
    }

    private static func refuse<Result>() throws -> Result {
        throw unavailableError()
    }
}

extension TrailTerminal {
    static var standardInputIsTTY: Bool {
        #if os(Windows)
        _isatty(_fileno(stdin)) != 0
        #else
        isatty(STDIN_FILENO) != 0
        #endif
    }

    static var standardOutputIsTTY: Bool {
        #if os(Windows)
        _isatty(_fileno(stdout)) != 0
        #else
        isatty(STDOUT_FILENO) != 0
        #endif
    }

    /// One line from the terminal with echo off (the prompt goes to stderr). Nil when stdin is not a
    /// terminal whose mode can be changed.
    static func readSecretWithoutEcho(prompt: String) throws -> String? {
        #if os(Windows)
        return nil
        #else
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var silent = original
        silent.c_lflag &= ~tcflag_t(ECHO)
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &silent) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) }
        FileHandle.standardError.write(Data(prompt.utf8))
        let line = readLine(strippingNewline: true)
        FileHandle.standardError.write(Data("\n".utf8))
        return line
        #endif
    }
}

// MARK: - trail devices wifi

/// "Use over Wi-Fi" for a device on a USB cable.
struct DeviceWifiCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wifi",
        abstract: "Use a physical device over Wi-Fi: turn its wireless connection on through the USB cable.",
        discussion: "Android: turns wireless debugging on through the cable and waits for the device's network route; no QR code and no code to type. iPhone and iPad: turns on the switches that let this Mac reach the device over Wi-Fi (Finder's \"Show this iPhone when on Wi-Fi\" and Xcode's \"Connect via network\") and returns once they are on; the route appears when the device announces itself on the network. The setting stays on afterwards."
    )

    @Argument(help: "Device ID, short reference or exact name of a physical device on a USB cable.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let device = self.device
        let json = json
        try await runCommand(command: "devices.wifi", json: json) { environment, output in
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Turning on Wi-Fi…"
            ) {
                try await environment.pairing.useOverWifi(device)
            }
            try output.success(
                command: "devices.wifi",
                payload: result,
                json: json,
                human: result.deviceID.map { "\($0) is set up for Wi-Fi. The setting stays on in the device." }
                    ?? "The device's Wi-Fi is on. The setting stays on in the device."
            )
        }
    }
}

// MARK: - trail devices connect / disconnect

struct DeviceConnectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Connect a paired physical Android device over Wi-Fi at its IP address and port.",
        discussion: "Use the \"IP address & Port\" its Wireless debugging screen shows (ipv4:port or [ipv6]:port); the port changes every time wireless debugging is turned on. If macOS refuses (adb_local_network_denied), allow Local Network for Trail in System Settings."
    )

    @Argument(help: "ipv4:port or [ipv6]:port from the device's Wireless debugging screen.")
    var address: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        let address = self.address
        let json = json
        try await runCommand(command: "devices.connect", json: json) { environment, output in
            let result = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Connecting over Wi-Fi…"
            ) {
                try await environment.pairing.connect(address)
            }
            try output.success(
                command: "devices.connect",
                payload: result,
                json: json,
                human: result.deviceID.map { "\($0) is connected over Wi-Fi." } ?? "Connected over Wi-Fi."
            )
        }
    }
}

struct DeviceDisconnectCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disconnect",
        abstract: "Drop the Wi-Fi route of a physical Android device.",
        discussion: "Give either the route's <ip:port> or --device <id> to drop every Wi-Fi route of that device. The device stays paired and a USB route stays; connect again with `trail devices connect <ip:port>` or `trail devices wifi <device>`."
    )

    @Argument(help: "ipv4:port or [ipv6]:port of the route to drop.")
    var address: String?

    @Option(name: .long, help: "Device ID, short reference or exact name: drop every Wi-Fi route of that device.")
    var device: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        guard (address == nil) != (device == nil) else {
            throw ValidationError("Give either <ip:port> or --device <id>.")
        }
    }

    mutating func run() async throws {
        let address = self.address
        let device = self.device
        let json = json
        try await runCommand(command: "devices.disconnect", json: json) { environment, output in
            if let address {
                let result = try await environment.pairing.disconnect(address)
                try output.success(
                    command: "devices.disconnect",
                    payload: result,
                    json: json,
                    human: "Wi-Fi route \(address) dropped."
                )
                return
            }
            let selected = try await selectDevice(explicitDeviceID: device, environment: environment, output: output)
            let result = try await environment.pairing.disconnectDevice(selected.deviceID)
            try output.success(
                command: "devices.disconnect",
                payload: result,
                json: json,
                human: "Wi-Fi of \(result.deviceID ?? selected.deviceID) disconnected."
            )
        }
    }
}

// MARK: - trail devices pair

struct DevicePairCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pair",
        abstract: "Pair a physical Android device over Wi-Fi without a cable, by QR code or by the code it shows.",
        discussion: """
        On the device: Developer options > Wireless debugging, then Pair device with QR code (the default: \
        Trail draws the code in this terminal, so it needs one, unless --desktop shows it in the Trail Desktop) or Pair device with pairing code (--code or \
        --code-stdin, plus --address ip:port of that screen when known; without it Trail looks for the \
        device on the network). The command follows the attempt until it ends. When the device is paired \
        but announced no Wi-Fi route, it ends successfully and says to run `trail devices connect <ip:port>`. \
        The QR code and the code are one-time secrets: the code is read without echo or from stdin, never \
        from an argument, and --json never contains either. Ctrl-C cancels the attempt.
        """
    )

    @Flag(name: .long, help: "Pair by QR code shown in this terminal (default).")
    var qr = false

    @Flag(name: .long, help: "Show the QR code in the Trail Desktop instead of this terminal.")
    var desktop = false

    @Flag(name: .long, help: "Pair by the 6-digit code the device shows, typed at a prompt without echo.")
    var code = false

    @Flag(name: .customLong("code-stdin"), help: "Pair by the 6-digit code read from stdin (never from an argument).")
    var codeStdin = false

    @Option(name: .long, help: "The pairing ip:port the device shows (code pairing only; optional).")
    var address: String?

    @Option(name: .long, help: "Seconds to follow the attempt before cancelling it (default 150).")
    var timeout: Int = 150

    @Flag(name: .long, help: "Emit one stable JSON result envelope (never the QR code or the code).")
    var json = false

    mutating func validate() throws {
        if qr, code || codeStdin {
            throw ValidationError("--qr cannot be combined with --code or --code-stdin.")
        }
        if desktop, code || codeStdin {
            throw ValidationError("--desktop shows a QR code; it does not apply to pairing by code.")
        }
        if code, codeStdin {
            throw ValidationError("Use either --code (prompt) or --code-stdin, not both.")
        }
        if address != nil, !(code || codeStdin) {
            throw ValidationError("--address applies to pairing by code (--code or --code-stdin).")
        }
        guard timeout > 0 else {
            throw ValidationError("--timeout must be a positive number of seconds.")
        }
    }

    private enum CodeSource {
        case qr
        case prompt
        case stdin
    }

    mutating func run() async throws {
        let source: CodeSource = codeStdin ? .stdin : code ? .prompt : .qr
        let address = self.address
        let desktop = self.desktop
        let followFor = Duration.seconds(timeout)
        let json = json
        try await runCommand(command: "devices.pair", json: json) { environment, output in
            let pairing = environment.pairing
            let typedCode = try await Self.readCode(source, environment: environment)
            if source == .qr, !desktop, !pairing.standardOutputIsTTY {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The QR code is drawn only on a terminal, and stdout is not one. Run this in a terminal, add --desktop to show it in the Trail Desktop, or pair by code with --code-stdin.",
                    details: [.init(key: "field", value: "qr")]
                )
            }
            let method: PhysicalDevicePairingMethod = source == .qr ? .qr : .code
            let ticket = try await withTrailProgress(
                environment: environment,
                json: json,
                stage: "Starting the pairing…"
            ) {
                try await pairing.start(method, typedCode, address)
            }
            let id = ticket.pairing.id

            if method == .qr {
                do {
                    if desktop {
                        // The link holds only the attempt id; the Desktop reads the QR from the daemon.
                        try pairing.openDesktopLink(TrailDesktopLink.pairing(id: id))
                        if !json { environment.writeStandardError("Scan the QR code shown in Trail Desktop.\n") }
                    } else {
                        try drawQRCode(ticket, json: json, environment: environment)
                    }
                } catch {
                    await cancelPairing(id, environment: environment, output: output)
                    throw error
                }
            } else if !json {
                environment.writeStandardError("\(ticket.pairing.progressText)\n")
            }

            var final = ticket.pairing
            if !final.state.isTerminal {
                let followed = try await followPairing(
                    id: id,
                    initial: final,
                    timeout: followFor,
                    environment: environment,
                    report: { pairing in
                        if !json { environment.writeStandardError("\(pairing.progressText)\n") }
                    }
                )
                switch followed.reason {
                case .ended:
                    final = followed.pairing
                case .interrupted:
                    await cancelPairing(id, environment: environment, output: output)
                    throw TrailClientError(code: .cancelled, message: "Pairing was cancelled.")
                case .timedOut:
                    await cancelPairing(id, environment: environment, output: output)
                    throw TrailClientError(
                        code: .timeout,
                        message: "The pairing did not finish in time and was cancelled."
                    )
                }
            }

            switch final.state {
            case .connected, .pairedNotConnected:
                try output.success(
                    command: "devices.pair",
                    payload: final,
                    json: json,
                    human: pairingResultText(final)
                )
            default:
                throw pairingFailure(final)
            }
        }
    }

    private static func readCode(_ source: CodeSource, environment: TrailCommandEnvironment) async throws -> String? {
        let typed: String
        switch source {
        case .qr:
            return nil
        case .prompt:
            guard environment.pairing.standardInputIsTTY,
                let line = try environment.pairing.readSecret("Pairing code (6 digits): ")
            else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "--code asks for the code on a terminal, and stdin is not one. Pipe it with --code-stdin instead.",
                    details: [.init(key: "field", value: "code")]
                )
            }
            typed = line
        case .stdin:
            typed = String(decoding: try environment.readStandardInput(), as: UTF8.self)
        }
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count == 6, trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
            // The value is never echoed: it is a secret.
            throw TrailClientError(
                code: .invalidArgument,
                message: "The pairing code is the 6 digits the device shows.",
                details: [.init(key: "field", value: "code")]
            )
        }
        return trimmed
    }
}

// MARK: - trail devices pairing

struct DevicePairingCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pairing",
        abstract: "Read, wait for or cancel a pairing attempt.",
        discussion: "Reads an attempt started by `trail devices pair` (its id is in `trail observe devicePairings`) and, with --wait, waits up to that many seconds for it to end. --cancel ends an attempt that is still waiting. Never prints the QR code or the pairing code."
    )

    @Argument(help: "The pairing attempt id.")
    var id: String

    @Option(name: .long, help: "Seconds to wait for the attempt to end, 0 to 120 (default 0: read now).")
    var wait: Int = 0

    @Flag(name: .long, help: "Cancel the attempt if it is still waiting.")
    var cancel = false

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func validate() throws {
        guard (0...120).contains(wait) else {
            throw ValidationError("--wait must be 0 to 120 seconds.")
        }
        if cancel, wait > 0 {
            throw ValidationError("--cancel cannot be combined with --wait.")
        }
    }

    mutating func run() async throws {
        let id = self.id
        let wait = wait
        let cancel = cancel
        let json = json
        try await runCommand(command: "devices.pairing", json: json) { environment, output in
            guard !id.isEmpty else {
                throw TrailClientError(
                    code: .invalidArgument,
                    message: "The pairing id must not be empty.",
                    details: [.init(key: "field", value: "id")]
                )
            }
            var pairing: PhysicalDevicePairing
            if cancel {
                pairing = try await environment.pairing.cancel(id)
            } else {
                // The ticket also carries the QR payload while a scan is awaited: only the state is
                // used here.
                pairing = try await environment.pairing.read(id).pairing
                if wait > 0, !pairing.state.isTerminal {
                    let followed = try await followPairing(
                        id: id,
                        initial: pairing,
                        timeout: .seconds(wait),
                        environment: environment,
                        report: { _ in }
                    )
                    pairing = followed.pairing
                }
            }
            try output.success(
                command: "devices.pairing",
                payload: pairing,
                json: json,
                human: pairingResultText(pairing)
            )
        }
    }
}

// MARK: - Shared pieces

private enum PairingFollowReason: Sendable {
    case ended
    case interrupted
    case timedOut
}

private final class LatestPairing: Sendable {
    private let state: Mutex<PhysicalDevicePairing>

    init(_ pairing: PhysicalDevicePairing) {
        state = Mutex(pairing)
    }

    var value: PhysicalDevicePairing { state.withLock { $0 } }

    func set(_ pairing: PhysicalDevicePairing) {
        state.withLock { $0 = pairing }
    }
}

/// Follows the `devicePairings` topic (push, no poll) until the attempt ends, the user interrupts or
/// `timeout` passes, calling `report` on every state change.
private func followPairing(
    id: String,
    initial: PhysicalDevicePairing,
    timeout: Duration,
    environment: TrailCommandEnvironment,
    report: @escaping @Sendable (PhysicalDevicePairing) -> Void
) async throws -> (pairing: PhysicalDevicePairing, reason: PairingFollowReason) {
    let latest = LatestPairing(initial)
    let stream = environment.pairing.observe()
    let reason = try await withThrowingTaskGroup(of: PairingFollowReason.self) { group in
        group.addTask {
            var lastState = initial.state
            for try await observed in stream {
                // Stale, current, dropped and resynchronized carry no state: the client reconnects
                // by itself and the next value is the truth.
                guard case let .value(list, _) = observed,
                    let pairing = list.pairings.first(where: { $0.id == id })
                else { continue }
                latest.set(pairing)
                if pairing.state != lastState {
                    lastState = pairing.state
                    report(pairing)
                }
                if pairing.state.isTerminal { return .ended }
            }
            throw TrailClientError(
                code: .daemonUnavailable,
                message: "The observation ended before the pairing finished.",
                retryable: true
            )
        }
        group.addTask {
            await environment.waitForInterrupt()
            try Task.checkCancellation()
            return .interrupted
        }
        group.addTask {
            try await environment.waitForDuration(timeout)
            return .timedOut
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else {
            throw TrailClientError(code: .internal, message: "The pairing wait produced no result.")
        }
        return first
    }
    return (latest.value, reason)
}

/// Best effort: a failed cancellation is reported, never swallowed.
private func cancelPairing(
    _ id: String,
    environment: TrailCommandEnvironment,
    output: TrailCommandOutput
) async {
    do {
        _ = try await environment.pairing.cancel(id)
    } catch {
        output.cleanupFailure(error, operation: "Cancelling the pairing")
    }
}

/// Draws the QR on the terminal (stdout; stderr when `--json` keeps stdout for the result). Callers
/// have checked stdout is a terminal. The payload is read once, here, and printed nowhere.
private func drawQRCode(
    _ ticket: PhysicalDevicePairingTicket,
    json: Bool,
    environment: TrailCommandEnvironment
) throws {
    guard let payload = ticket.qrPayload else {
        throw TrailClientError(code: .internal, message: "The daemon returned no QR code for the pairing.")
    }
    let qr = try PhysicalDevicePairingQRCode(payload: payload)
    let text =
        "\n" + qr.terminalLines().joined(separator: "\n") + "\n\n"
        + "On the device: Developer options > Wireless debugging > Pair device with QR code, then scan this code.\n"
        + "It works once, for about 2 minutes, on this network only. Ctrl-C cancels.\n"
    if json {
        environment.writeStandardError(text)
    } else {
        environment.writeStandardOutput(text)
    }
}

private extension PhysicalDevicePairing {
    /// What the person reads while an attempt runs.
    var progressText: String {
        switch state {
        case .waitingForScan: "Waiting for the QR code to be scanned…"
        case .discovering: "Looking for the device on the network…"
        case .pairing: "Pairing…"
        case .paired: "Paired. Waiting for the device's Wi-Fi route…"
        case .connecting: "Connecting…"
        case .connected: "Connected."
        case .pairedNotConnected: "Paired; the device announced no Wi-Fi route."
        case .failed: "Pairing failed."
        case .cancelled: "Pairing cancelled."
        case .expired: "Pairing expired."
        }
    }
}

func pairingResultText(_ pairing: PhysicalDevicePairing) -> String {
    switch pairing.state {
    case .connected:
        return "Paired and connected\(pairing.deviceID.map { ": " + $0 } ?? "")."
    case .pairedNotConnected:
        return "Paired\(pairing.deviceID.map { " " + $0 } ?? ""), but the device announced no Wi-Fi route.\n"
            + "On its Wireless debugging screen, read \"IP address & Port\" and run: trail devices connect <ip:port>"
    case .failed, .expired:
        let why = pairing.diagnostic.map { ": \($0.message) [\($0.code)]" } ?? ""
        return "Pairing \(pairing.id) \(pairing.state.rawValue)\(why)"
    case .cancelled:
        return "Pairing \(pairing.id) was cancelled."
    case .waitingForScan, .discovering, .pairing, .paired, .connecting:
        return "Pairing \(pairing.id): \(pairing.progressText)"
    }
}

/// The failure of an attempt that ended without a device: the diagnostic's own code rides as the
/// `diagnostic` detail, which the shared guidance turns into the next step.
private func pairingFailure(_ pairing: PhysicalDevicePairing) -> TrailClientError {
    let code: TrailClientErrorCode =
        switch pairing.state {
        case .expired: .timeout
        case .cancelled: .cancelled
        default: .hostTransportUnavailable
        }
    return TrailClientError(
        code: code,
        message: pairing.diagnostic?.message ?? "The pairing \(pairing.state.rawValue).",
        details: pairing.diagnostic.map { [TrailErrorDetail(key: "diagnostic", value: $0.code)] } ?? []
    )
}
