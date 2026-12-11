import Foundation

#if canImport(FoundationNetworking)
    /// swift-corelibs-foundation (Linux) keeps a URLSession timeout in whole seconds: anything under
    /// one second fires at once as `-1001` (measured: 0.5 s and 0.9 s failed in under
    /// 5 ms against a local server that answered in 1 ms). Every timeout handed to URLSession goes
    /// through `host(_:)`.
    public enum URLSessionTimeout {
        /// `seconds` rounded up to whole seconds, at least one.
        public static func host(_ seconds: TimeInterval) -> TimeInterval {
            max(1, seconds.rounded(.up))
        }
    }
#else
    /// Apple's URLSession honors fractional timeouts; see the Linux branch for why this exists.
    public enum URLSessionTimeout {
        public static func host(_ seconds: TimeInterval) -> TimeInterval {
            seconds
        }
    }
#endif
