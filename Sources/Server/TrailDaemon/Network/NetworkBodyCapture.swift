import Foundation
import NIOCore
import TrailTools

enum NetworkTrafficLimits {
    static let maximumCapturedBodyBytes = 10 * 1_024 * 1_024
}

struct NetworkTrafficdBody: Sendable, Equatable {
    let data: Data
    let byteCount: Int
    let contentType: String?
    let mediaType: String?
    let charset: String?
    let contentEncoding: String?
    let filename: String?

    func summary(reference: NetworkBodyReference? = nil) throws -> NetworkBodySummary {
        try NetworkBodySummary(
            byteCount: byteCount,
            capturedByteCount: data.count,
            truncated: data.count < byteCount,
            contentType: contentType,
            reference: reference
        )
    }
}

struct NetworkProxyObservation: Sendable {
    let event: NetworkEvent
    let capturedBody: NetworkTrafficdBody?

    init(event: NetworkEvent, capturedBody: NetworkTrafficdBody? = nil) {
        self.event = event
        self.capturedBody = capturedBody
    }
}

struct NetworkBodyCapture: Sendable {
    private(set) var byteCount = 0
    private(set) var prefix = Data()
    let maximumCapturedBytes: Int

    init(maximumCapturedBytes: Int = NetworkTrafficLimits.maximumCapturedBodyBytes) {
        precondition(maximumCapturedBytes >= 0)
        self.maximumCapturedBytes = maximumCapturedBytes
        prefix.reserveCapacity(min(maximumCapturedBytes, 64 * 1_024))
    }

    mutating func observe(_ buffer: ByteBuffer) {
        let readable = buffer.readableBytes
        let (observedByteCount, overflowed) = byteCount.addingReportingOverflow(readable)
        byteCount = overflowed ? Int.max : observedByteCount
        let remaining = maximumCapturedBytes - prefix.count
        guard remaining > 0, readable > 0 else { return }
        let captured = min(remaining, readable)
        if let bytes = buffer.getBytes(at: buffer.readerIndex, length: captured) {
            prefix.append(contentsOf: bytes)
        }
    }

    func summary(contentType: String?) throws -> NetworkBodySummary? {
        try capturedBody(contentType: contentType)?.summary()
    }

    func capturedBody(
        contentType: String?,
        contentEncoding: String? = nil,
        contentDisposition: String? = nil,
        url: String? = nil
    ) -> NetworkTrafficdBody? {
        guard byteCount > 0 else { return nil }
        let contentTypeMetadata = Self.contentTypeMetadata(contentType)
        return NetworkTrafficdBody(
            data: prefix,
            byteCount: byteCount,
            contentType: Self.bounded(contentType, maximumBytes: 1_024),
            mediaType: contentTypeMetadata.mediaType,
            charset: contentTypeMetadata.charset,
            contentEncoding: Self.bounded(contentEncoding, maximumBytes: 256),
            filename: Self.bounded(
                Self.filename(contentDisposition) ?? Self.filename(url: url),
                maximumBytes: 4_096
            )
        )
    }

    private static func contentTypeMetadata(_ contentType: String?) -> (
        mediaType: String?,
        charset: String?
    ) {
        let parts = headerParts(contentType)
        let mediaType = bounded(parts.first?.lowercased(), maximumBytes: 1_024)
        let parameters = headerParameters(parts.dropFirst())
        return (
            mediaType,
            bounded(parameters["charset"]?.lowercased(), maximumBytes: 256)
        )
    }

    private static func filename(_ contentDisposition: String?) -> String? {
        let parameters = headerParameters(headerParts(contentDisposition).dropFirst())
        if let encoded = parameters["filename*"] {
            let value = encoded.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                .last.map(String.init) ?? encoded
            return value.removingPercentEncoding ?? value
        }
        return parameters["filename"]
    }

    private static func filename(url: String?) -> String? {
        guard let url,
              let components = URLComponents(string: url)
        else { return nil }
        return components.percentEncodedPath
            .split(separator: "/", omittingEmptySubsequences: true)
            .last
            .map(String.init)
            .flatMap { $0.removingPercentEncoding ?? $0 }
    }

    private static func headerParameters<S: Sequence>(_ parts: S) -> [String: String]
    where S.Element == String {
        var parameters: [String: String] = [:]
        for part in parts {
            guard let separator = part.firstIndex(of: "=") else { continue }
            let name = part[..<separator]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            var value = part[part.index(after: separator)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if value.count >= 2, value.first == "\"", value.last == "\"" {
                value.removeFirst()
                value.removeLast()
                value = value.replacingOccurrences(of: "\\\"", with: "\"")
            }
            if !name.isEmpty, !value.isEmpty, parameters[name] == nil {
                parameters[name] = value
            }
        }
        return parameters
    }

    private static func headerParts(_ value: String?) -> [String] {
        guard let value else { return [] }
        var result: [String] = []
        var current = ""
        var quoted = false
        var escaped = false
        for character in value {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\", quoted {
                current.append(character)
                escaped = true
            } else if character == "\"" {
                quoted.toggle()
                current.append(character)
            } else if character == ";", !quoted {
                if let part = trimmed(current) { result.append(part) }
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(character)
            }
        }
        if let part = trimmed(current) { result.append(part) }
        return result
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func bounded(_ value: String?, maximumBytes: Int) -> String? {
        guard let value = trimmed(value),
              value.utf8.count <= maximumBytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return value
    }
}
