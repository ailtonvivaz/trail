import CoreGraphics
import Foundation
import ImageIO
import IOSurface
import Testing
@testable import TrailIOSSimulator

@Suite("Real iOS Simulator screenshot benchmarks")
struct IOSSimulatorScreenshotBenchmarkTests {
    @Test(
        "SimulatorKit framebuffer copy and PNG encode",
        .enabled(if: ProcessInfo.processInfo.environment["TRAIL_REAL_IOS_SCREENSHOT_BENCHMARK_UDID"] != nil)
    )
    func simulatorKitFramebufferPNG() throws {
        let environment = ProcessInfo.processInfo.environment
        let deviceUDID = try #require(environment["TRAIL_REAL_IOS_SCREENSHOT_BENCHMARK_UDID"])
        let iterations = max(
            2,
            Int(environment["TRAIL_REAL_IOS_SCREENSHOT_BENCHMARK_ITERATIONS"] ?? "10") ?? 10
        )
        let outputPath = environment["TRAIL_REAL_IOS_SCREENSHOT_BENCHMARK_OUTPUT"]

        let callbackQueue = DispatchQueue(label: "trail.screenshot-benchmark.simulator-kit")
        let setupStarted = DispatchTime.now().uptimeNanoseconds
        let connection = try SimulatorKitFramebufferBackend().connect(
            deviceUDID: deviceUDID,
            callbackQueue: callbackQueue
        )
        defer { connection.close() }
        let descriptors = try connection.descriptors()
        let registrations = try descriptors.map { descriptor in
            try connection.register(
                descriptor: descriptor,
                frameChanged: {},
                topologyChanged: {}
            )
        }
        defer {
            for registration in registrations {
                connection.unregister(registration)
            }
        }
        let setupNanoseconds = DispatchTime.now().uptimeNanoseconds - setupStarted

        var samples: [Sample] = []
        var lastPNG = Data()
        for _ in 0 ..< iterations {
            let lookupStarted = DispatchTime.now().uptimeNanoseconds
            let frame = try #require(
                descriptors.compactMap { connection.currentFrame(for: $0) }.max {
                    $0.area < $1.area
                }
            )
            let lookupNanoseconds = DispatchTime.now().uptimeNanoseconds - lookupStarted
            let encoded = try Self.encodePNG(frame)
            samples.append(Sample(
                lookupNanoseconds: lookupNanoseconds,
                copyNanoseconds: encoded.copyNanoseconds,
                encodeNanoseconds: encoded.encodeNanoseconds,
                totalNanoseconds: lookupNanoseconds + encoded.copyNanoseconds + encoded.encodeNanoseconds,
                byteCount: encoded.png.count
            ))
            lastPNG = encoded.png
        }

        if let outputPath {
            try lastPNG.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        }
        let measured = Array(samples.dropFirst())
        let report = Report(
            deviceUDID: deviceUDID,
            width: try #require(Self.pngPixelSize(lastPNG)).width,
            height: try #require(Self.pngPixelSize(lastPNG)).height,
            setupMilliseconds: Self.milliseconds(setupNanoseconds),
            samples: samples,
            warm: try #require(!measured.isEmpty ? Summary(samples: measured) : nil)
        )
        let data = try JSONEncoder.pretty.encode(report)
        print("TRAIL_SCREENSHOT_BENCHMARK \(String(decoding: data, as: UTF8.self))")

        #expect(!lastPNG.isEmpty)
        #expect(report.width > 0)
        #expect(report.height > 0)
    }

    private static func encodePNG(
        _ frame: IOSSimulatorFramebuffer
    ) throws -> (png: Data, copyNanoseconds: UInt64, encodeNanoseconds: UInt64) {
        let width = frame.width
        let height = frame.height
        let rowByteCount = width.multipliedReportingOverflow(by: 4)
        try #require(!rowByteCount.overflow)
        let bytesPerRow = rowByteCount.partialValue
        let payloadByteCount = bytesPerRow.multipliedReportingOverflow(by: height)
        try #require(!payloadByteCount.overflow)
        var pixels = Data(count: payloadByteCount.partialValue)

        let copyStarted = DispatchTime.now().uptimeNanoseconds
        var surfaceSeed: UInt32 = 0
        #expect(IOSurfaceLock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess)
        let sourceBase = IOSurfaceGetBaseAddress(frame.surface)
        let sourceBytesPerRow = IOSurfaceGetBytesPerRow(frame.surface)
        try pixels.withUnsafeMutableBytes { destination in
            let destinationBase = try #require(destination.baseAddress)
            for row in 0 ..< height {
                memcpy(
                    destinationBase.advanced(by: row * bytesPerRow),
                    sourceBase.advanced(by: row * sourceBytesPerRow),
                    bytesPerRow
                )
            }
        }
        #expect(IOSurfaceUnlock(frame.surface, .readOnly, &surfaceSeed) == kIOReturnSuccess)
        let copyNanoseconds = DispatchTime.now().uptimeNanoseconds - copyStarted

        let encodeStarted = DispatchTime.now().uptimeNanoseconds
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)
        )
        let image = try #require(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            output,
            "public.png" as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        let png = output as Data
        let encodeNanoseconds = DispatchTime.now().uptimeNanoseconds - encodeStarted
        return (png, copyNanoseconds, encodeNanoseconds)
    }

    private static func pngPixelSize(_ png: Data) -> (width: Int, height: Int)? {
        guard png.count >= 24 else { return nil }
        func uint32(at offset: Int) -> UInt32 {
            png[offset ..< offset + 4].reduce(into: UInt32(0)) { value, byte in
                value = (value << 8) | UInt32(byte)
            }
        }
        return (Int(uint32(at: 16)), Int(uint32(at: 20)))
    }

    private static func milliseconds(_ nanoseconds: UInt64) -> Double {
        Double(nanoseconds) / 1_000_000
    }
}

private struct Sample: Codable {
    let lookupMilliseconds: Double
    let copyMilliseconds: Double
    let encodeMilliseconds: Double
    let totalMilliseconds: Double
    let byteCount: Int

    init(
        lookupNanoseconds: UInt64,
        copyNanoseconds: UInt64,
        encodeNanoseconds: UInt64,
        totalNanoseconds: UInt64,
        byteCount: Int
    ) {
        lookupMilliseconds = Double(lookupNanoseconds) / 1_000_000
        copyMilliseconds = Double(copyNanoseconds) / 1_000_000
        encodeMilliseconds = Double(encodeNanoseconds) / 1_000_000
        totalMilliseconds = Double(totalNanoseconds) / 1_000_000
        self.byteCount = byteCount
    }
}

private struct Summary: Codable {
    let lookupMedianMilliseconds: Double
    let copyMedianMilliseconds: Double
    let encodeMedianMilliseconds: Double
    let totalMedianMilliseconds: Double
    let totalP95Milliseconds: Double
    let byteCount: Int

    init(samples: [Sample]) {
        lookupMedianMilliseconds = Self.median(samples.map(\.lookupMilliseconds))
        copyMedianMilliseconds = Self.median(samples.map(\.copyMilliseconds))
        encodeMedianMilliseconds = Self.median(samples.map(\.encodeMilliseconds))
        totalMedianMilliseconds = Self.median(samples.map(\.totalMilliseconds))
        totalP95Milliseconds = Self.percentile(samples.map(\.totalMilliseconds), percentile: 0.95)
        byteCount = samples.last?.byteCount ?? 0
    }

    private static func median(_ values: [Double]) -> Double {
        percentile(values, percentile: 0.5)
    }

    private static func percentile(_ values: [Double], percentile: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let index = Int((Double(sorted.count - 1) * percentile).rounded(.up))
        return sorted[min(index, sorted.count - 1)]
    }
}

private struct Report: Codable {
    let deviceUDID: String
    let width: Int
    let height: Int
    let setupMilliseconds: Double
    let samples: [Sample]
    let warm: Summary
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
