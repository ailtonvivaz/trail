import ArgumentParser
import Foundation
import TrailClient
#if canImport(CoreImage)
import CoreImage
#endif

/// `trail remote …`: Trail Remote's access to this Mac, the same actions as the Desktop's
/// Settings and the MCP tool (`TrailRemoteAccessAction`).
struct RemoteCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remote",
        abstract: "Let a paired iPhone or iPad use this Mac's devices over the local network.",
        subcommands: [
            RemoteStatusCommand.self,
            RemoteEnableCommand.self,
            RemoteDisableCommand.self,
            RemotePairCommand.self,
            RemoteResumeCommand.self,
            RemoteAllowCommand.self,
            RemoteRefuseCommand.self,
            RemoteRevokeCommand.self,
        ],
        defaultSubcommand: RemoteStatusCommand.self
    )
}

struct RemoteStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Whether remote access is on, this Mac's addresses, paired devices and devices waiting."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.status, command: "remote status", json: json)
    }
}

struct RemoteEnableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Turn remote access on: a TLS listener on the local network, for paired devices only."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.enable, command: "remote enable", json: json)
    }
}

struct RemoteDisableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Turn remote access off and close every remote connection."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.disable, command: "remote disable", json: json)
    }
}

struct RemotePairCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pair",
        abstract: "Show a pairing link and QR to scan with Trail on the iPhone or iPad; it works once, for two minutes.",
        discussion: """
        The link holds a secret: use it only on the device you mean to pair. The Mac still asks \
        to allow the device: read the code it shows, then run \
        `trail remote allow <request> --code <code>`.
        """
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope (it includes the one-time pairing URL).")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.pair, command: "remote pair", json: json)
    }
}

struct RemoteAllowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "allow",
        abstract: "Allow a device waiting to pair, with the six-digit code it shows."
    )

    @Argument(help: "Request ID, as `trail remote status` prints it.")
    var request: String

    @Option(name: .long, help: "The six digits shown on the iPhone or iPad (a wrong code leaves it waiting).")
    var code: String?

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        // A request that waits is a link or a nearby one (a QR pairs without waiting), and both
        // need the code the device shows: the person types what is on the device in hand.
        guard let code, code.count == 6, code.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw ValidationError(
                "Allowing a device needs --code <6 digits>: the code shown on the iPhone or iPad that is asking."
            )
        }
        try await runRemoteAccess(.allow(requestID: request, code: code), command: "remote allow", json: json)
    }
}

struct RemoteResumeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resume",
        abstract: "Accept nearby pairing again after three refused or expired requests paused it."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.resumeNearby, command: "remote resume", json: json)
    }
}

struct RemoteRefuseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "refuse",
        abstract: "Refuse a device waiting to pair."
    )

    @Argument(help: "Request ID, as `trail remote status` prints it.")
    var request: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.refuse(requestID: request), command: "remote refuse", json: json)
    }
}

struct RemoteRevokeCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "revoke",
        abstract: "Forget a paired device and close its connections; it must pair again."
    )

    @Argument(help: "Client ID, as `trail remote status` prints it.")
    var client: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runRemoteAccess(.revoke(clientID: client), command: "remote revoke", json: json)
    }
}

private func runRemoteAccess(_ action: TrailRemoteAccessAction, command: String, json: Bool) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let status = try await environment.remoteAccess(action)
        try output.success(
            command: command,
            payload: RemoteAccessPayload(status: status),
            json: json,
            human: RemoteAccessText.describe(status, showingQR: action == .pair)
        )
    }
}

/// The status as the daemon sends it, plus where to install Trail on the iPhone or iPad.
private struct RemoteAccessPayload: Encodable {
    let status: TrailRemoteAccessStatus

    private enum ExtraKeys: String, CodingKey {
        case iosAppURL
    }

    func encode(to encoder: any Encoder) throws {
        try status.encode(to: encoder)
        var extra = encoder.container(keyedBy: ExtraKeys.self)
        try extra.encode(TrailRemoteDistribution.testFlightURL, forKey: .iosAppURL)
    }
}

enum RemoteAccessText {
    static func describe(_ status: TrailRemoteAccessStatus, showingQR: Bool, now: Date = Date()) -> String {
        var lines: [String] = []
        if status.enabled {
            let state = status.listening ? "on" : "on, but the listener is not running"
            lines.append("Remote access: \(state), port \(status.port)")
            if !status.addresses.isEmpty {
                lines.append("Addresses: \(status.addresses.joined(separator: ", "))")
            }
            if status.localNetworkDenied {
                lines.append(
                    "Local Network: denied by macOS, so Trail for iPhone and iPad cannot find this Mac. "
                        + "Allow Trail in System Settings › Privacy & Security › Local Network."
                )
            }
        } else {
            lines.append("Remote access: off (turn it on with `trail remote enable`)")
        }
        lines.append("Fingerprint: \(grouped(status.fingerprint))")
        lines.append("Trail for iPhone and iPad (TestFlight): \(TrailRemoteDistribution.testFlightURL)")

        if let session = status.pairingSession {
            let seconds = max(0, Int(session.expiresAt.timeIntervalSince(now).rounded()))
            if showingQR {
                lines.append("")
                lines.append(contentsOf: qrLines(session.pairingURL))
                lines.append("Pairing link: \(session.pairingURL)")
                lines.append(
                    "Scan the QR or open the link in Trail on the iPhone or iPad. It holds a secret: use it only on that device, never share or log it. Works once, for \(seconds) s."
                )
                lines.append("Then allow the device with `trail remote allow <request> --code <code>`.")
            } else {
                lines.append("Pairing open for \(seconds) s (`trail remote pair` shows the QR).")
            }
        }

        if !status.pendingRequests.isEmpty {
            lines.append("")
            lines.append("Waiting to pair:")
            for request in status.pendingRequests {
                let origin = request.origin.map { ", from \(printable($0))" } ?? ""
                lines.append(
                    "  \(printable(request.requestID))  \(printable(request.deviceName)) (\(printable(request.deviceModel)))  \(request.kind.rawValue)\(origin)  code \(printable(request.confirmationCode))"
                )
            }
            lines.append("Allow with `trail remote allow <request> --code <code>`, typing the code the device shows.")
        }

        if !status.recentDirectPairings.isEmpty {
            lines.append("")
            lines.append("Paired by QR in the last minutes:")
            for pairing in status.recentDirectPairings {
                let origin = pairing.origin.map { ", from \(printable($0))" } ?? ""
                lines.append(
                    "  \(printable(pairing.clientID))  \(printable(pairing.deviceName)) (\(printable(pairing.deviceModel)))\(origin), \(ISO8601DateFormatter().string(from: pairing.pairedAt))"
                )
            }
            lines.append("Not you? Forget it with `trail remote revoke <client>`.")
        }

        if status.enabled {
            lines.append("")
            lines.append(nearbyLine(status.nearbyPairing, now: now))
        }

        lines.append("")
        if status.clients.isEmpty {
            lines.append("Paired devices: none")
        } else {
            lines.append("Paired devices:")
            for client in status.clients {
                let seen = client.lastSeenAt.map { "last seen \(ISO8601DateFormatter().string(from: $0))" }
                    ?? "never connected"
                // A device in use renews its certificate long before this date; one past it pairs again.
                let expiry = client.certificateExpiresAt.map {
                    $0 > Date()
                        ? "certificate until \(ISO8601DateFormatter().string(from: $0))"
                        : "certificate expired \(ISO8601DateFormatter().string(from: $0)), must pair again"
                }
                let facts = [seen, expiry].compactMap(\.self).joined(separator: ", ")
                lines.append("  \(printable(client.clientID))  \(printable(client.deviceName)) (\(printable(client.deviceModel)))  \(facts)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func nearbyLine(_ state: TrailRemoteNearbyPairingState, now: Date) -> String {
        if let until = state.pausedUntil, until > now {
            let seconds = Int(until.timeIntervalSince(now).rounded(.up))
            return "Nearby pairing: paused for \(seconds) s after refused requests (`trail remote resume` lifts it)"
        }
        if state.accepting { return "Nearby pairing: accepting" }
        return state.approverPresent
            ? "Nearby pairing: not accepting"
            : "Nearby pairing: not accepting (open Trail on this Mac to approve)"
    }

    /// What the daemon sends, without control or format characters, so nothing a device chose
    /// for its name can drive the terminal (the daemon already refuses such names at pairing).
    static func printable(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
        return String(String.UnicodeScalarView(kept).prefix(128))
    }

    /// `ab12cd34…` in groups of four, so a person can compare it with the device.
    static func grouped(_ fingerprint: String) -> String {
        var groups: [String] = []
        var rest = Substring(fingerprint)
        while !rest.isEmpty {
            groups.append(String(rest.prefix(4)))
            rest = rest.dropFirst(4)
        }
        return groups.joined(separator: " ")
    }

    /// The QR in half blocks: two modules per character row, with the quiet zone.
    static func qrLines(_ text: String) -> [String] {
        guard let modules = qrModules(text) else {
            return ["Pairing URL: \(text)"]
        }
        let size = modules.count
        let quiet = 2
        func dark(_ row: Int, _ column: Int) -> Bool {
            let r = row - quiet, c = column - quiet
            guard r >= 0, c >= 0, r < size, c < size else { return false }
            return modules[r][c]
        }
        let span = size + quiet * 2
        var lines: [String] = []
        var row = 0
        while row < span {
            var line = ""
            for column in 0..<span {
                // Light text on a dark terminal: a dark module is a space.
                switch (dark(row, column), dark(row + 1, column)) {
                case (false, false): line.append("█")
                case (false, true): line.append("▀")
                case (true, false): line.append("▄")
                case (true, true): line.append(" ")
                }
            }
            lines.append(line)
            row += 2
        }
        return lines
    }

    private static func qrModules(_ text: String) -> [[Bool]]? {
        #if canImport(CoreImage)
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let image = filter.outputImage else { return nil }
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        guard width > 0, width == height else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height)
        let context = CIContext(options: [.useSoftwareRenderer: true])
        context.render(
            image,
            toBitmap: &pixels,
            rowBytes: width,
            bounds: extent,
            format: .L8,
            colorSpace: nil
        )
        return (0..<height).map { row in
            (0..<width).map { column in pixels[row * width + column] < 128 }
        }
        #else
        return nil
        #endif
    }
}
