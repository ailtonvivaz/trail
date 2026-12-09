import Foundation

public struct NetworkProxyConfiguration: Codable, Hashable, Sendable {
    public let host: String
    public let port: Int
    public let caCertificatePath: String?
    public let trafficID: String
    public let applicationID: String

    public init(
        host: String = "127.0.0.1",
        port: Int,
        caCertificatePath: String? = nil,
        trafficID: String,
        applicationID: String
    ) throws {
        guard !host.isEmpty, host == host.trimmingCharacters(in: .whitespacesAndNewlines),
              (1 ... 65_535).contains(port),
              !trafficID.isEmpty,
              trafficID == trafficID.trimmingCharacters(in: .whitespacesAndNewlines),
              !applicationID.isEmpty,
              applicationID == applicationID.trimmingCharacters(in: .whitespacesAndNewlines)
        else {
            throw TrailClientError(code: .invalidArgument, message: "Invalid Network configuration.")
        }
        self.host = host
        self.port = port
        self.caCertificatePath = caCertificatePath
        self.trafficID = trafficID
        self.applicationID = applicationID
    }

    private enum CodingKeys: String, CodingKey {
        case host, port, caCertificatePath
        case trafficID = "trafficId"
        case applicationID = "applicationId"
    }
}

public struct NetworkProxyConfigurationResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let proxy: String
    public let mechanism: String
    public let caInstalled: Bool
    public let requiresRelaunch: Bool
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case generation, proxy, mechanism, caInstalled, requiresRelaunch, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct NetworkProxyClearResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let cleared: Bool
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case generation, cleared, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
    }
}

public struct NetworkProxyProbeResult: Codable, Hashable, Sendable {
    public let deviceID: String
    public let sessionID: String
    public let generation: UInt64
    public let verified: Bool
    public let trafficID: String?
    public let processID: Int?
    public let reason: String?
    public let metadata: ResponseMetadata

    private enum CodingKeys: String, CodingKey {
        case generation, verified, reason, metadata
        case deviceID = "deviceId"
        case sessionID = "sessionId"
        case trafficID = "trafficId"
        case processID = "processId"
    }
}
