import Foundation
import Synchronization
import TrailLogging
import TrailRuntime

/// One device as usbmuxd reports it. A phone reachable over USB and Wi-Fi is two entries (two mux
/// ids) with one serial number; `IOSDeviceRegistry` merges them.
public struct USBMuxdDevice: Sendable, Hashable {
    public let muxID: Int
    /// The hardware UDID (usbmuxd's `SerialNumber`).
    public let udid: String
    public let transport: DeviceTransport
    /// The device's IP address on the network entry (`Properties.NetworkAddress`); nil for USB entries
    /// and when usbmuxd gives none or one this client cannot read.
    public let networkAddress: String?

    public init(muxID: Int, udid: String, transport: DeviceTransport, networkAddress: String? = nil) {
        self.muxID = muxID
        self.udid = udid
        self.transport = transport
        self.networkAddress = networkAddress
    }
}

/// A pair record as usbmuxd stores it. `data` is the raw plist (handed to the Rust library as is); it holds
/// the host private key, so never log it.
public struct IOSPairRecord: Sendable {
    public let data: Data
    public let hostID: String

    public init(data: Data, hostID: String) {
        self.data = data
        self.hostID = hostID
    }
}

public enum USBMuxdEvent: Sendable, Hashable {
    case attached(USBMuxdDevice)
    case detached(muxID: Int)
    /// usbmuxd saved a pairing record for the device: the user tapped Trust and the host finished pairing.
    case paired(muxID: Int)
}

/// Client of `/var/run/usbmuxd` (plist protocol): a `ListDevices` snapshot and a `Listen` event
/// stream. Pure Swift; no lockdown and no TLS here, so presence stays cheap.
public struct USBMuxdClient: Sendable {
    public static let defaultSocketPath = "/var/run/usbmuxd"
    static let progName = "trail"
    private static let logger = TrailLogger(.ios, "usbmuxd")

    private let socketPath: String
    private let requestTimeoutSeconds: Int

    public init(socketPath: String = USBMuxdClient.defaultSocketPath, requestTimeoutSeconds: Int = 5) {
        self.socketPath = socketPath
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }

    /// The devices attached right now.
    public func listDevices() async throws -> [USBMuxdDevice] {
        let path = socketPath
        let timeout = requestTimeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    let socket = try USBMuxdSocket(path: path, receiveTimeoutSeconds: timeout)
                    defer { socket.close() }
                    try socket.send(USBMuxdWire.encode(Self.request("ListDevices"), tag: 1))
                    let reply = try Self.readMessage(from: socket)
                    guard let list = reply["DeviceList"] as? [[String: Any]] else {
                        throw TrailError(
                            code: .hostTransportUnavailable,
                            message: "usbmuxd answered ListDevices without a device list."
                        )
                    }
                    return list.compactMap(Self.device(fromAttachedMessage:))
                })
            }
        }
    }

    /// This Mac's pair record for `udid`, read with `ReadPairRecord`. Answers even when usbmuxd does not list
    /// the phone. Nil when usbmuxd has no record for that UDID. The record holds the host private key: never
    /// log its bytes.
    public func readPairRecord(udid: String) async throws -> IOSPairRecord? {
        let path = socketPath
        let timeout = requestTimeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Result {
                    let socket = try USBMuxdSocket(path: path, receiveTimeoutSeconds: timeout)
                    defer { socket.close() }
                    var request = Self.request("ReadPairRecord")
                    request["PairRecordID"] = udid
                    try socket.send(USBMuxdWire.encode(request, tag: 1))
                    let reply = try Self.readMessage(from: socket)
                    guard let data = reply["PairRecordData"] as? Data else {
                        // usbmuxd answers a missing record with a Result carrying a non-zero Number.
                        if reply["Number"] is Int { return nil }
                        throw TrailError(
                            code: .hostTransportUnavailable,
                            message: "usbmuxd answered ReadPairRecord without a record or a result."
                        )
                    }
                    guard let record = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                          let hostID = record["HostID"] as? String, !hostID.isEmpty
                    else {
                        throw TrailError(
                            code: .hostTransportUnavailable,
                            message: "usbmuxd returned a pair record without a HostID."
                        )
                    }
                    return IOSPairRecord(data: data, hostID: hostID)
                })
            }
        }
    }

    /// Attach, detach and pairing events, starting with an `attached` per device already present. Ends with
    /// an error when usbmuxd goes away; ends cleanly when the consumer stops iterating.
    public func listen() -> AsyncThrowingStream<USBMuxdEvent, any Error> {
        let path = socketPath
        return AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
            let socket: USBMuxdSocket
            do {
                socket = try USBMuxdSocket(path: path)
                try socket.send(USBMuxdWire.encode(Self.request("Listen"), tag: 1))
                let result = try Self.readMessage(from: socket)
                guard (result["Number"] as? Int) == 0 else {
                    socket.close()
                    throw TrailError(
                        code: .hostTransportUnavailable,
                        message: "usbmuxd refused the Listen request."
                    )
                }
            } catch {
                continuation.finish(throwing: error)
                return
            }
            continuation.onTermination = { @Sendable _ in socket.close() }
            let reader = Thread {
                do {
                    while true {
                        let message = try Self.readMessage(from: socket)
                        switch message["MessageType"] as? String {
                        case "Attached":
                            if let device = Self.device(fromAttachedMessage: message) {
                                continuation.yield(.attached(device))
                            }
                        case "Detached":
                            if let muxID = message["DeviceID"] as? Int {
                                continuation.yield(.detached(muxID: muxID))
                            }
                        case "Paired":
                            if let muxID = message["DeviceID"] as? Int {
                                continuation.yield(.paired(muxID: muxID))
                            }
                        default:
                            // Result… carries nothing presence needs.
                            continue
                        }
                    }
                } catch {
                    socket.close()
                    continuation.finish(throwing: error)
                }
            }
            reader.name = "app.vivaz.trail.usbmuxd-listen"
            reader.qualityOfService = .utility
            reader.start()
        }
    }

    private static func request(_ messageType: String) -> [String: Any] {
        [
            "MessageType": messageType,
            "ClientVersionString": progName,
            "ProgName": progName,
            "kLibUSBMuxVersion": 3,
        ]
    }

    private static func readMessage(from socket: USBMuxdSocket) throws -> [String: Any] {
        let header = try USBMuxdWire.decodeHeader(socket.receive(count: USBMuxdWire.headerLength))
        let body = header.bodyLength == 0 ? Data() : try socket.receive(count: header.bodyLength)
        return try USBMuxdWire.decodeBody(body)
    }

    private static func device(fromAttachedMessage message: [String: Any]) -> USBMuxdDevice? {
        guard let muxID = message["DeviceID"] as? Int,
              let properties = message["Properties"] as? [String: Any],
              let udid = properties["SerialNumber"] as? String, !udid.isEmpty
        else {
            logger.debug("usbmuxd device entry without an id or serial number was skipped")
            return nil
        }
        guard IOSDeviceUDID.isWellFormed(udid) else {
            // The value later names files; a malformed one is ignored rather than trusted.
            logger.debug(
                "usbmuxd device entry with a malformed serial number was skipped",
                ["mux": .private(muxID), "length": .private(udid.count)]
            )
            return nil
        }
        let transport: DeviceTransport
        switch properties["ConnectionType"] as? String {
        case "USB": transport = .usb
        case "Network": transport = .network
        default:
            logger.debug(
                "usbmuxd device entry with an unknown connection type was skipped",
                ["mux": .private(muxID)]
            )
            return nil
        }
        var networkAddress: String?
        if transport == .network {
            if let data = properties["NetworkAddress"] as? Data {
                networkAddress = USBMuxdNetworkAddress.text(from: data)
                if networkAddress == nil {
                    logger.debug(
                        "usbmuxd network entry with an unreadable NetworkAddress",
                        ["mux": .private(muxID), "length": .private(data.count)]
                    )
                }
            } else {
                logger.debug("usbmuxd network entry without a NetworkAddress", ["mux": .private(muxID)])
            }
        }
        return USBMuxdDevice(muxID: muxID, udid: udid, transport: transport, networkAddress: networkAddress)
    }
}

/// Reads the `sockaddr` usbmuxd puts in `Properties.NetworkAddress` (Darwin layout: byte 0 length, byte 1
/// family; `sockaddr_in` keeps the IPv4 address at 4..<8, `sockaddr_in6` the IPv6 one at 8..<24).
enum USBMuxdNetworkAddress {
    private static let inet: UInt8 = 2
    private static let inet6: UInt8 = 30

    static func text(from data: Data) -> String? {
        bytes(data)
    }

    private static func bytes(_ data: Data) -> String? {
        let b = [UInt8](data)
        guard b.count >= 2 else { return nil }
        switch b[1] {
        case inet:
            guard b.count >= 8 else { return nil }
            return b[4..<8].map(String.init).joined(separator: ".")
        case inet6:
            guard b.count >= 24 else { return nil }
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: b[8..<24]) }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            // Link-local text carries no scope here: the scope id lives outside these 16 bytes.
            return String(cString: buffer)
        default:
            return nil
        }
    }
}

/// Where `IOSNetworkDiscovery` reads this Mac's pair record of a phone (the `HostID` for the `authTag` match and the
/// bytes the library connects with).
public protocol IOSPairRecordReading: Sendable {
    func readPairRecord(udid: String) async throws -> IOSPairRecord?
}

extension USBMuxdClient: IOSPairRecordReading {}
