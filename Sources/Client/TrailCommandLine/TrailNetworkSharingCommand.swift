import ArgumentParser
import Foundation
import TrailClient

/// `trail network-sharing …`: the same state and changes as Trail Desktop's Settings › Network.
struct NetworkSharingCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "network-sharing",
        abstract: "Let physical devices on the same Wi-Fi open chosen domains through this Mac's network and VPN.",
        discussion: """
        Add a domain, turn it on, then add each device once per Wi-Fi network. Only the domains go through \
        this Mac; everything else on the device goes straight out. Trail relays encrypted traffic without \
        opening it.
        """,
        subcommands: [
            NetworkSharingStatusCommand.self,
            NetworkSharingEnableCommand.self,
            NetworkSharingDisableCommand.self,
            NetworkSharingAddDomainCommand.self,
            NetworkSharingRemoveDomainCommand.self,
            NetworkSharingAddDeviceCommand.self,
            NetworkSharingRemoveDeviceCommand.self,
        ],
        defaultSubcommand: NetworkSharingStatusCommand.self
    )
}

struct NetworkSharingStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Whether sharing is on, this Mac's address, the domains and the devices."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network-sharing status", json: json) { environment, output in
            let status = try await environment.networkSharing()
            try output.success(
                command: "network-sharing status", payload: status, json: json,
                human: NetworkSharingText.describe(status)
            )
        }
    }
}

struct NetworkSharingEnableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "enable",
        abstract: "Turn sharing on; it needs at least one domain and stays on after a restart."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runNetworkSharingChange(.enabled(true), command: "network-sharing enable", json: json)
    }
}

struct NetworkSharingDisableCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "disable",
        abstract: "Turn sharing off and close the devices' connections; they stay in the list."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runNetworkSharingChange(.enabled(false), command: "network-sharing disable", json: json)
    }
}

struct NetworkSharingAddDomainCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-domain",
        abstract: "Send a host, or the hosts a pattern with * matches, through this Mac."
    )

    @Argument(help: "A host name, or a pattern where * is any characters: hml.example.com is that host only, '*.example.com' its subdomains, 'hml-*.example.com' the hosts that match. Quote a pattern.")
    var domain: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runNetworkSharingChange(.addDomain(domain), command: "network-sharing add-domain", json: json)
    }
}

struct NetworkSharingRemoveDomainCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove-domain",
        abstract: "Stop sending a domain through this Mac; removing the last one turns sharing off."
    )

    @Argument(help: "The domain, as `trail network-sharing status` prints it.")
    var domain: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runNetworkSharingChange(.removeDomain(domain), command: "network-sharing remove-domain", json: json)
    }
}

struct NetworkSharingAddDeviceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add-device",
        abstract: "Show a QR code for the device's camera; it opens a page with the steps and works once, for 90 seconds.",
        discussion: "The link is a secret: open it only on the device you mean to add, on a Wi-Fi network you trust."
    )

    @Flag(name: .long, help: "Emit one stable JSON result envelope (it includes the one-time link).")
    var json = false

    mutating func run() async throws {
        try await runCommand(command: "network-sharing add-device", json: json) { environment, output in
            let invitation = try await environment.startNetworkSharingInvitation()
            let seconds = max(0, Int(invitation.expiresAt.timeIntervalSinceNow.rounded()))
            let lines = RemoteAccessText.qrLines(invitation.url) + [
                "Link: \(invitation.url)",
                "Scan it with the camera of the device, on the same Wi-Fi as this Mac, and follow the page. "
                    + "Works once, for \(seconds) s.",
            ]
            try output.success(
                command: "network-sharing add-device", payload: invitation, json: json,
                human: lines.joined(separator: "\n")
            )
        }
    }
}

struct NetworkSharingRemoveDeviceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove-device",
        abstract: "Stop a device from using this Mac's network and close its connections."
    )

    @Argument(help: "Device ID, as `trail network-sharing status` prints it.")
    var device: String

    @Flag(name: .long, help: "Emit one stable JSON result envelope.")
    var json = false

    mutating func run() async throws {
        try await runNetworkSharingChange(.removeDevice(id: device), command: "network-sharing remove-device", json: json)
    }
}

private func runNetworkSharingChange(
    _ change: TrailNetworkSharingChange, command: String, json: Bool
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let status = try await environment.changeNetworkSharing(change)
        try output.success(command: command, payload: status, json: json, human: NetworkSharingText.describe(status))
    }
}

enum NetworkSharingText {
    static func describe(_ status: TrailNetworkSharingStatus) -> String {
        var lines: [String] = []
        if !status.enabled {
            lines.append("Network sharing: off (turn it on with `trail network-sharing enable`)")
        } else if status.listening {
            lines.append("Network sharing: on, at \(status.addresses.joined(separator: ", ")) port \(status.port)")
        } else if status.issue == .portUnavailable {
            lines.append("Network sharing: on, but Trail couldn't open port \(status.port)")
        } else {
            lines.append("Network sharing: on, but this Mac is not on a local network")
        }
        lines.append(status.domains.isEmpty
            ? "Domains: none (add one with `trail network-sharing add-domain <domain>`)"
            : "Domains: \(status.domains.joined(separator: ", "))")
        guard !status.devices.isEmpty else {
            return (lines + ["Devices: none (add one with `trail network-sharing add-device`)"]).joined(separator: "\n")
        }
        lines.append("Devices:")
        for device in status.devices {
            let name = device.name.map(RemoteAccessText.printable) ?? kindName(device.kind)
            let address = device.ipAddress.map { ", \($0)" } ?? ""
            lines.append("  \(device.id)  \(name)\(address), \(use(device))")
        }
        return lines.joined(separator: "\n")
    }

    private static func use(_ device: TrailNetworkSharingDevice) -> String {
        if device.addressChanged { return "set up with an address this Mac no longer has, add it again" }
        if device.inUse { return "in use" }
        guard let lastUsedAt = device.lastUsedAt else { return "its Wi-Fi settings do not use this Mac yet" }
        return "last used \(ISO8601DateFormatter().string(from: lastUsedAt))"
    }

    private static func kindName(_ kind: TrailNetworkSharingDevice.Kind) -> String {
        switch kind {
        case .iphone: "iPhone"
        case .ipad: "iPad"
        case .android: "Android device"
        case .other: "Device"
        }
    }
}
