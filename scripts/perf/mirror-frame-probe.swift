// Counts the mirror frames a window really presents, as the person sees them: captures one window
// (ScreenCaptureKit, desktop-independent, up to 120 Hz), hashes a crop of each delivered frame and keeps
// the times where the crop changed. Prints JSON: distinct frames per second, interval p50/p95/max and the
// share of intervals above 25 / 50 ms. The crop keeps the inspector's own redraws (tree refresh) out.
//
//   swift scripts/perf/mirror-frame-probe.swift --window <CGWindowID> --seconds 30 \
//       --crop <x,y,w,h normalized in the window> [--scale 1|2] [--label <state>]
//   PROBE_DUMP=<file.png> saves the 30th frame to check the crop.
//
// Needs Screen Recording for the terminal. Captures by window id only (never the whole screen).
import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

struct Options {
    var window: CGWindowID = 0
    var seconds: Double = 30
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var label = ""
    /// Backing scale of the display the window is on (1 on a non-Retina external monitor).
    var scale = 2.0

    init(_ args: [String]) {
        var index = 1
        func next() -> String { index += 1; return args[index] }
        while index < args.count {
            switch args[index] {
            case "--window": window = CGWindowID(next())!
            case "--seconds": seconds = Double(next())!
            case "--label": label = next()
            case "--scale": scale = Double(next())!
            case "--crop":
                let parts = next().split(separator: ",").compactMap { Double($0) }
                precondition(parts.count == 4, "--crop x,y,w,h")
                crop = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            default: fatalError("unknown argument \(args[index])")
            }
            index += 1
        }
        precondition(window != 0, "--window <id> is required")
    }
}

final class FrameCounter: NSObject, SCStreamOutput, @unchecked Sendable {
    let crop: CGRect
    private let lock = NSLock()
    private var lastHash: UInt64?
    private(set) var changes: [Double] = []
    private(set) var delivered = 0

    init(crop: CGRect) { self.crop = crop }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pixels = buffer.imageBuffer else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
        let hash = Self.hash(pixels, crop: crop)
        lock.lock(); defer { lock.unlock() }
        delivered += 1
        if delivered == 30, let dump = ProcessInfo.processInfo.environment["PROBE_DUMP"] {
            let image = CIImage(cvPixelBuffer: pixels)
            if let cg = CIContext().createCGImage(image, from: image.extent) {
                let rep = NSBitmapImageRep(cgImage: cg)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dump))
            }
        }
        if hash != lastHash {
            lastHash = hash
            changes.append(time)
        }
    }

    /// FNV-1a over every 4th pixel of every 4th row of the crop (BGRA).
    static func hash(_ pixels: CVPixelBuffer, crop: CGRect) -> UInt64 {
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return 0 }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let x0 = Int(crop.minX * Double(width)), x1 = Int(crop.maxX * Double(width))
        let y0 = Int(crop.minY * Double(height)), y1 = Int(crop.maxY * Double(height))
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        let bytes = base.assumingMemoryBound(to: UInt32.self)
        var y = max(0, y0)
        while y < min(height, y1) {
            let row = bytes.advanced(by: y * stride / 4)
            var x = max(0, x0)
            while x < min(width, x1) {
                hash = (hash ^ UInt64(row[x])) &* 0x0000_0100_0000_01b3
                x += 4
            }
            y += 4
        }
        return hash
    }

    func snapshot() -> (changes: [Double], delivered: Int) {
        lock.lock(); defer { lock.unlock() }
        return (changes, delivered)
    }
}

func percentile(_ sorted: [Double], _ p: Double) -> Double {
    guard !sorted.isEmpty else { return 0 }
    return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
}

// ScreenCaptureKit needs a CoreGraphics connection; a bare executable has none until AppKit makes it.
_ = NSApplication.shared
let options = Options(CommandLine.arguments)
let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
guard let window = content.windows.first(where: { $0.windowID == options.window }) else {
    FileHandle.standardError.write("window \(options.window) not found\n".data(using: .utf8)!)
    exit(1)
}
let configuration = SCStreamConfiguration()
let scale = options.scale
configuration.width = Int(window.frame.width * scale)
configuration.height = Int(window.frame.height * scale)
configuration.minimumFrameInterval = CMTime(value: 1, timescale: 120)
configuration.pixelFormat = kCVPixelFormatType_32BGRA
configuration.queueDepth = 8
configuration.showsCursor = false
let counter = FrameCounter(crop: options.crop)
let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: nil)
try stream.addStreamOutput(counter, type: .screen, sampleHandlerQueue: DispatchQueue(label: "probe"))
try await stream.startCapture()
try await Task.sleep(for: .seconds(options.seconds))
try await stream.stopCapture()

let (changes, delivered) = counter.snapshot()
let intervals = zip(changes.dropFirst(), changes).map { ($0 - $1) * 1000 }.sorted()
let span = (changes.last ?? 0) - (changes.first ?? 0)
let result: [String: Any] = [
    "label": options.label,
    "seconds": options.seconds,
    "deliveredFrames": delivered,
    "distinctFrames": changes.count,
    "distinctFps": span > 0 ? Double(changes.count - 1) / span : 0,
    "intervalMs": [
        "p50": percentile(intervals, 0.5), "p95": percentile(intervals, 0.95), "max": intervals.last ?? 0,
    ],
    "over25ms": intervals.isEmpty ? 0 : Double(intervals.filter { $0 > 25 }.count) / Double(intervals.count),
    "over50ms": intervals.isEmpty ? 0 : Double(intervals.filter { $0 > 50 }.count) / Double(intervals.count),
]
let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
