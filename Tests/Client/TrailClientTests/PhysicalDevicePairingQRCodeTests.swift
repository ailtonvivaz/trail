import Foundation
import Testing

@testable import TrailClient

@Suite("Physical device pairing QR code")
struct PhysicalDevicePairingQRCodeTests {
    private static let payload = "WIFI:T:ADB;S:trail-1a2b3c4d;P:9f8e7d6c5b4a;;"

    @Test("the payload becomes a square module matrix with the finder patterns in three corners")
    func modules() throws {
        let code = try PhysicalDevicePairingQRCode(payload: Self.payload)
        let side = code.modules.count

        #expect(side >= 21)
        #expect((side - 21) % 4 == 0)
        #expect(code.modules.allSatisfy { $0.count == side })
        // A finder pattern is a 7x7 ring around a 3x3 block: dark all along its edge.
        for (row, column) in [(0, 0), (0, side - 7), (side - 7, 0)] {
            for offset in 0..<7 {
                #expect(code.modules[row][column + offset])
                #expect(code.modules[row + 6][column + offset])
                #expect(code.modules[row + offset][column])
                #expect(code.modules[row + offset][column + 6])
            }
            #expect(code.modules[row + 3][column + 3])
        }
    }

    @Test("an empty payload is refused")
    func empty() {
        #expect(throws: PhysicalDevicePairingQRCode.Failure.emptyPayload) {
            _ = try PhysicalDevicePairingQRCode(payload: "")
        }
    }

    @Test("the terminal drawing is black on white, two module rows per line, and never the payload")
    func terminal() throws {
        let code = try PhysicalDevicePairingQRCode(payload: Self.payload)
        let lines = code.terminalLines()
        let quiet = PhysicalDevicePairingQRCode.quietZone

        #expect(lines.count == (code.modules.count + quiet * 2 + 1) / 2)
        #expect(lines.allSatisfy { $0.hasPrefix("\u{1B}[38;5;16;48;5;231m") && $0.hasSuffix("\u{1B}[0m") })
        let widths = Set(lines.map { $0.count - "\u{1B}[38;5;16;48;5;231m".count - "\u{1B}[0m".count })
        #expect(widths == [code.modules.count + quiet * 2])
        #expect(lines.joined().contains("9f8e7d6c5b4a") == false)
        // The first drawn line is all quiet zone: spaces only.
        let first = lines[0]
            .replacingOccurrences(of: "\u{1B}[38;5;16;48;5;231m", with: "")
            .replacingOccurrences(of: "\u{1B}[0m", with: "")
        #expect(first.allSatisfy { $0 == " " })
    }

    @Test("the PNG is a black-on-white image sized by the scale and the quiet zone")
    func png() throws {
        let code = try PhysicalDevicePairingQRCode(payload: Self.payload)
        let data = try code.pngData(scale: 4)

        #expect(data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        // IHDR: width and height, big endian, at bytes 16...23.
        let width = data[16..<20].reduce(0) { $0 << 8 | Int($1) }
        let height = data[20..<24].reduce(0) { $0 << 8 | Int($1) }
        #expect(width == (code.modules.count + 8) * 4)
        #expect(height == width)
    }

    @Test("it prints without the modules' source text")
    func description() throws {
        let code = try PhysicalDevicePairingQRCode(payload: Self.payload)
        #expect(!String(describing: code).contains("9f8e7d6c5b4a"))
        #expect(!String(reflecting: code).contains("trail-1a2b3c4d"))
    }
}
