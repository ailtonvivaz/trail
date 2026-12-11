#if !canImport(Network) && !os(Linux)
    func makePlatformSetupNetworkMonitor() -> any PlatformSetupNetworkMonitoring {
        AssumedReachablePlatformSetupNetworkMonitor()
    }

    /// No reachability source on this host: the watchdog only sees stalls, never "no network".
    struct AssumedReachablePlatformSetupNetworkMonitor: PlatformSetupNetworkMonitoring {
        func reachability() -> AsyncStream<Bool> {
            AsyncStream(Bool.self, bufferingPolicy: .bufferingNewest(1)) { $0.yield(true) }
        }
    }
#endif
