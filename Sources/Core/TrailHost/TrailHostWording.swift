#if os(macOS)
    /// How Trail's own text names the computer it runs on: "this Mac" on macOS, where every sentence
    /// was written; a neutral "this computer" on the other hosts (Linux) so the CLI, MCP and daemon
    /// never tell a Linux user about their Mac.
    public enum TrailHostWording {
        public static let thisHost = "this Mac"
        public static let thisHostPossessive = "this Mac's"
    }
#else
    /// How Trail's own text names the computer it runs on: "this Mac" on macOS, where every sentence
    /// was written; a neutral "this computer" on the other hosts (Linux) so the CLI, MCP and daemon
    /// never tell a Linux user about their Mac.
    public enum TrailHostWording {
        public static let thisHost = "this computer"
        public static let thisHostPossessive = "this computer's"
    }
#endif
