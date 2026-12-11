import Foundation


/// The QR code of a pairing (`PhysicalDevicePairingTicket.qrPayload`) as a module matrix, drawn for
/// a terminal or encoded as a PNG. One renderer for the CLI and the MCP, so both show the same
/// code. The payload is a secret: the type keeps only the modules, never prints or encodes the
/// text it came from, and every caller draws it without logging it.
public struct PhysicalDevicePairingQRCode: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Square matrix, `true` for a dark module, row 0 on top. No quiet zone.
    public let modules: [[Bool]]

    /// Why a payload could not become a code. `init(payload:)` and `pngData(scale:)` come from the
    /// host's renderer (`+CoreImage` on Apple platforms, `+Portable` on Linux).
    public enum Failure: Error, Equatable, Sendable {
        case emptyPayload
        case generationFailed
    }


    public init(modules: [[Bool]]) {
        self.modules = modules
    }

    public var description: String { "PhysicalDevicePairingQRCode(\(modules.count)x\(modules.count) modules)" }
    public var debugDescription: String { description }

    /// Quiet zone every QR needs around it, in modules.
    public static let quietZone = 2

    /// The code as terminal lines: two module rows per text line (half blocks), black on white
    /// whatever the terminal's theme, with a quiet zone. The lines carry ANSI colors, so draw them
    /// only on a terminal.
    public func terminalLines() -> [String] {
        let margin = Self.quietZone
        let side = modules.count + margin * 2
        func dark(_ row: Int, _ column: Int) -> Bool {
            let r = row - margin
            let c = column - margin
            guard r >= 0, c >= 0, r < modules.count, c < modules.count else { return false }
            return modules[r][c]
        }
        let start = "\u{1B}[38;5;16;48;5;231m"
        let reset = "\u{1B}[0m"
        var lines: [String] = []
        var row = 0
        while row < side {
            var text = start
            for column in 0..<side {
                switch (dark(row, column), dark(row + 1, column)) {
                case (true, true): text += "█"
                case (true, false): text += "▀"
                case (false, true): text += "▄"
                case (false, false): text += " "
                }
            }
            lines.append(text + reset)
            row += 2
        }
        return lines
    }
}
