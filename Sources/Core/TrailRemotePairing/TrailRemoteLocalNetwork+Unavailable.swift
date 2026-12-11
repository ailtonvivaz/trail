#if !canImport(Darwin) && !canImport(Glibc)
    import Foundation

    extension TrailRemoteLocalNetwork {
        /// Hosts without interface listing here yet (Windows): no address counts as on-link.
        public static func interfaceAddresses() -> [InterfaceAddress] { [] }
    }
#endif
