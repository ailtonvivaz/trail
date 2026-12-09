import Darwin
import Foundation

/// The single-frame mmap contract shared with the injected iOS camera hook.
///
/// The arena is deliberately updated in place and can only grow. A guest process may keep the
/// file mapped for its entire lifetime, so replacing or shrinking it would invalidate mapped
/// pages. Publication writes the payload first and the sequence-bearing header last.
public final class CameraFrameArena: @unchecked Sendable {
    public static let headerByteCount = 32
    public static let magic: UInt32 = 0x544D_4652 // "TMFR"
    public static let version: UInt32 = 1
    public static let maximumDimension = 4_096

    public struct Header: Equatable, Sendable {
        public let width: Int
        public let height: Int
        public let bytesPerRow: Int
        public let sequence: UInt32

        public init(width: Int, height: Int, bytesPerRow: Int, sequence: UInt32) {
            self.width = width
            self.height = height
            self.bytesPerRow = bytesPerRow
            self.sequence = sequence
        }
    }

    public struct Frame: Equatable, Sendable {
        public let header: Header
        public let bgra: Data

        public init(header: Header, bgra: Data) {
            self.header = header
            self.bgra = bgra
        }
    }

    public enum ArenaError: Error, Equatable, Sendable {
        case invalidGeometry(width: Int, height: Int)
        case invalidPayload(expected: Int, actual: Int)
        case sizeOverflow
        case openFailed(path: String, errno: Int32)
        case statFailed(path: String, errno: Int32)
        case resizeFailed(path: String, errno: Int32)
        case readFailed(path: String, errno: Int32)
        case writeFailed(path: String, errno: Int32)
    }

    public let fileURL: URL

    // Safety invariant for `@unchecked Sendable`: every descriptor operation and every sequence
    // read/update is performed while this lock is held. No pointer or descriptor escapes.
    private let lock = NSLock()

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Ensures capacity for a fixed geometry without replacing or shrinking the file.
    ///
    /// This is capacity preparation only: it retains the existing payload and header and does not
    /// advance the sequence. A new geometry becomes visible to the guest only when `publish`
    /// writes a complete matching payload.
    @discardableResult
    public func reserve(width: Int, height: Int) throws -> UInt32 {
        try lock.withLock {
            let layout = try Self.layout(width: width, height: height)
            return try withDescriptor { descriptor in
                let sequence = try readHeader(descriptor: descriptor)?.sequence ?? 0
                try growIfNeeded(descriptor: descriptor, byteCount: layout.totalBytes)
                return sequence
            }
        }
    }

    /// Publishes one BGRA frame. Payload lands first; the new sequence is visible only after the
    /// full frame has been written.
    @discardableResult
    public func publish(width: Int, height: Int, bgra: Data) throws -> UInt32 {
        try lock.withLock {
            let layout = try Self.layout(width: width, height: height)
            guard bgra.count == layout.payloadBytes else {
                throw ArenaError.invalidPayload(expected: layout.payloadBytes, actual: bgra.count)
            }
            return try withDescriptor { descriptor in
                let previous = try readHeader(descriptor: descriptor)?.sequence ?? 0
                let sequence = Self.nextSequence(after: previous)
                try growIfNeeded(descriptor: descriptor, byteCount: layout.totalBytes)
                try writeAll(bgra, descriptor: descriptor, offset: off_t(Self.headerByteCount))
                try writeAll(
                    Self.encodeHeader(
                        width: width,
                        height: height,
                        bytesPerRow: layout.bytesPerRow,
                        sequence: sequence
                    ),
                    descriptor: descriptor,
                    offset: 0
                )
                return sequence
            }
        }
    }

    public func currentHeader() throws -> Header? {
        try lock.withLock {
            try withDescriptor(createIfMissing: false) { descriptor in
                try readHeader(descriptor: descriptor)
            }
        }
    }

    /// Atomically copies the currently published frame from this arena instance.
    /// Absence or an incomplete header is `nil`; descriptor failures remain explicit errors.
    public func currentFrame() throws -> Frame? {
        try lock.withLock {
            try withDescriptor(createIfMissing: false) { descriptor in
                guard let header = try readHeader(descriptor: descriptor) else { return nil }
                let (minimumBytesPerRow, rowOverflow) = header.width.multipliedReportingOverflow(by: 4)
                let (payloadByteCount, payloadOverflow) = header.bytesPerRow
                    .multipliedReportingOverflow(by: header.height)
                guard !rowOverflow, !payloadOverflow,
                      header.bytesPerRow == minimumBytesPerRow,
                      payloadByteCount > 0
                else { return nil }

                var payload = Data(count: payloadByteCount)
                var completed = 0
                while completed < payloadByteCount {
                    let count = payload.withUnsafeMutableBytes { raw -> Int in
                        guard let baseAddress = raw.baseAddress else { return 0 }
                        return pread(
                            descriptor,
                            baseAddress.advanced(by: completed),
                            payloadByteCount - completed,
                            off_t(Self.headerByteCount + completed)
                        )
                    }
                    if count < 0, errno == EINTR { continue }
                    guard count >= 0 else {
                        throw ArenaError.readFailed(path: fileURL.path, errno: errno)
                    }
                    guard count > 0 else { return nil }
                    completed += count
                }
                return Frame(header: header, bgra: payload)
            }
        }
    }

    public static func decodeHeader(_ data: Data) -> Header? {
        guard data.count >= headerByteCount else { return nil }
        let words = stride(from: 0, to: headerByteCount, by: 4).map { offset -> UInt32 in
            data.withUnsafeBytes { raw in
                let value = raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                return UInt32(littleEndian: value)
            }
        }
        guard words[0] == magic, words[1] == version,
              words[2] > 0, words[3] > 0, words[4] > 0, words[5] > 0,
              words[2] <= maximumDimension, words[3] <= maximumDimension
        else { return nil }
        return Header(
            width: Int(words[2]),
            height: Int(words[3]),
            bytesPerRow: Int(words[4]),
            sequence: words[5]
        )
    }

    static func nextSequence(after previous: UInt32) -> UInt32 {
        let next = previous &+ 1
        return next == 0 ? 1 : next
    }

    private struct Layout {
        let bytesPerRow: Int
        let payloadBytes: Int
        let totalBytes: Int
    }

    private static func layout(width: Int, height: Int) throws -> Layout {
        guard width > 0, height > 0,
              width <= maximumDimension, height <= maximumDimension
        else {
            throw ArenaError.invalidGeometry(width: width, height: height)
        }
        let (bytesPerRow, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (payloadBytes, payloadOverflow) = bytesPerRow.multipliedReportingOverflow(by: height)
        let (totalBytes, totalOverflow) = payloadBytes.addingReportingOverflow(headerByteCount)
        guard !rowOverflow, !payloadOverflow, !totalOverflow,
              totalBytes <= Int(Int64.max),
              width <= Int(UInt32.max),
              height <= Int(UInt32.max),
              bytesPerRow <= Int(UInt32.max)
        else { throw ArenaError.sizeOverflow }
        return Layout(
            bytesPerRow: bytesPerRow,
            payloadBytes: payloadBytes,
            totalBytes: totalBytes
        )
    }

    private static func encodeHeader(
        width: Int,
        height: Int,
        bytesPerRow: Int,
        sequence: UInt32
    ) -> Data {
        let words: [UInt32] = [
            magic,
            version,
            UInt32(width),
            UInt32(height),
            UInt32(bytesPerRow),
            sequence,
            0, // pixel format 0 = BGRA32
            0, // reserved
        ]
        var data = Data(capacity: headerByteCount)
        for var word in words.map({ $0.littleEndian }) {
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func withDescriptor<T>(
        createIfMissing: Bool = true,
        _ body: (Int32) throws -> T
    ) throws -> T {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let flags = createIfMissing ? (O_RDWR | O_CREAT) : O_RDONLY
        let descriptor = Darwin.open(fileURL.path, flags, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard descriptor >= 0 else {
            if !createIfMissing, errno == ENOENT { return try body(-1) }
            throw ArenaError.openFailed(path: fileURL.path, errno: errno)
        }
        defer { Darwin.close(descriptor) }
        return try body(descriptor)
    }

    private func readHeader(descriptor: Int32) throws -> Header? {
        guard descriptor >= 0 else { return nil }
        var data = Data(count: Self.headerByteCount)
        let count = data.withUnsafeMutableBytes { raw in
            pread(descriptor, raw.baseAddress, Self.headerByteCount, 0)
        }
        if count == 0 { return nil }
        guard count >= 0 else {
            throw ArenaError.readFailed(path: fileURL.path, errno: errno)
        }
        guard count == Self.headerByteCount else { return nil }
        return Self.decodeHeader(data)
    }

    private func growIfNeeded(descriptor: Int32, byteCount: Int) throws {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ArenaError.statFailed(path: fileURL.path, errno: errno)
        }
        guard status.st_size < off_t(byteCount) else { return }
        guard ftruncate(descriptor, off_t(byteCount)) == 0 else {
            throw ArenaError.resizeFailed(path: fileURL.path, errno: errno)
        }
    }

    private func writeAll(_ data: Data, descriptor: Int32, offset: off_t) throws {
        var completed = 0
        while completed < data.count {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let baseAddress = raw.baseAddress else { return 0 }
                return pwrite(
                    descriptor,
                    baseAddress.advanced(by: completed),
                    data.count - completed,
                    offset + off_t(completed)
                )
            }
            if written < 0, errno == EINTR { continue }
            guard written > 0 else {
                throw ArenaError.writeFailed(path: fileURL.path, errno: errno)
            }
            completed += written
        }
    }
}
