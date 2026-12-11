import Foundation
import TrailClient

extension TrailClientAuthor {
    /// The kind as a technical term ("CLI", "MCP", "Trail Desktop").
    public var kindTitle: LocalizedStringResource {
        switch kind {
        case .cli: "presence.kind.cli"
        case .mcp: "presence.kind.mcp"
        case .desktop: "presence.kind.desktop"
        case .remote: "presence.kind.remote"
        case .test, .unknown, .daemon: "presence.kind.other"
        }
    }

    /// The client's own name (data), else its kind: what the pill and VoiceOver say.
    public var displayName: String { name ?? String(localized: kindTitle) }
}
