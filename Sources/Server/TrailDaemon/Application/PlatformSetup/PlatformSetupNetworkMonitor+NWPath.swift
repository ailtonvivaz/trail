#if canImport(Network)
    import Foundation
    import Network

    func makePlatformSetupNetworkMonitor() -> any PlatformSetupNetworkMonitoring {
        NWPathPlatformSetupNetworkMonitor()
    }

    struct NWPathPlatformSetupNetworkMonitor: PlatformSetupNetworkMonitoring {
        func reachability() -> AsyncStream<Bool> {
            AsyncStream(Bool.self, bufferingPolicy: .bufferingNewest(1)) { continuation in
                let monitor = NWPathMonitor()
                monitor.pathUpdateHandler = { path in
                    continuation.yield(path.status == .satisfied)
                }
                continuation.onTermination = { @Sendable _ in monitor.cancel() }
                monitor.start(queue: DispatchQueue(label: "app.vivaz.trail.platform-setup-network"))
            }
        }
    }
#endif
