import Crypto
import Foundation
import TrailLogging
import TrailTools

enum NetworkTrafficArtifactError: Error, Equatable, Sendable {
    case invalidTrafficID
    case trafficNotFound(trafficID: String)
    case corruptManifest(reason: String)
    case corruptEventLog(line: Int, reason: String)
    case invalidBackfillLimit(Int)
    case eventTooLarge(byteCount: Int)
    case tooManyEvents(count: Int)
    case incompleteHAR(flowID: String, field: String)
    case io(operation: String, path: String, description: String)
}

/// Resolves opaque traffic identities to content-addressed on-disk artifact stores.
/// Traffic IDs never participate in paths directly.
actor NetworkTrafficArtifactRegistry {
    private let directory: URL
    private let logger: TrailLogger
    private var stores: [String: NetworkTrafficArtifactStore] = [:]

    init(
        directory: URL,
        logger: TrailLogger = TrailLogger(.daemon, "network-artifacts")
    ) {
        self.directory = directory.standardizedFileURL
        self.logger = logger
    }

    func openTraffic(_ trafficID: String) async throws -> NetworkTrafficArtifactStore {
        let store = try resolvedStore(trafficID)
        try await store.prepare(createIfMissing: true)
        return store
    }

    func existingTraffic(_ trafficID: String) async throws -> NetworkTrafficArtifactStore {
        let store = try resolvedStore(trafficID)
        try await store.prepare(createIfMissing: false)
        return store
    }

    private func resolvedStore(_ trafficID: String) throws -> NetworkTrafficArtifactStore {
        guard Self.isValidTrafficID(trafficID) else {
            throw NetworkTrafficArtifactError.invalidTrafficID
        }
        if let existing = stores[trafficID] { return existing }
        let digest = SHA256.hash(data: Data(trafficID.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let store = NetworkTrafficArtifactStore(
            trafficID: trafficID,
            directory: directory.appendingPathComponent(digest, isDirectory: true),
            logger: logger
        )
        stores[trafficID] = store
        return store
    }

    private static func isValidTrafficID(_ value: String) -> Bool {
        !value.isEmpty
            && value.utf8.count <= 255
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

/// Append-only event journal plus bounded content-addressed bodies for one traffic.
actor NetworkTrafficArtifactStore {
    private struct Manifest: Codable, Sendable {
        let version: Int
        let trafficID: String
    }

    private struct FoldedFlow {
        var request: NetworkEvent?
        var response: NetworkEvent?
        var timing: NetworkTiming?
    }

    private static let manifestVersion = 1
    private static let manifestFilename = "traffic.json"
    private static let eventLogFilename = "events.jsonl"
    private static let maximumEventBytes = 4 * 1_024 * 1_024
    private static let maximumBackfillEvents = 5_000
    private static let maximumExportEvents = 100_000
    private static let bodyLimits = try! NetworkBodyStoreLimits(
        maximumCapturedBytesPerBody: NetworkTrafficLimits.maximumCapturedBodyBytes,
        maximumStoredBytes: 256 * 1_024 * 1_024,
        maximumEntryCount: 2_048
    )

    nonisolated let trafficID: String
    private let directory: URL
    private let bodyStore: NetworkBodyStore
    private let logger: TrailLogger
    private var prepared = false

    init(trafficID: String, directory: URL, logger: TrailLogger) {
        self.trafficID = trafficID
        self.directory = directory.standardizedFileURL
        bodyStore = NetworkBodyStore(
            directory: directory.appendingPathComponent("bodies", isDirectory: true),
            limits: Self.bodyLimits
        )
        self.logger = logger
    }

    func prepare(createIfMissing: Bool) async throws {
        if prepared { return }
        if !FileManager.default.fileExists(atPath: directory.path) {
            guard createIfMissing else {
                throw NetworkTrafficArtifactError.trafficNotFound(trafficID: trafficID)
            }
            try performIO(operation: "create-traffic-directory", url: directory) {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            }
        }

        let manifestURL = directory.appendingPathComponent(Self.manifestFilename)
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            let data: Data = try performIO(operation: "read-traffic-manifest", url: manifestURL) {
                try Data(contentsOf: manifestURL)
            }
            let manifest: Manifest
            do {
                manifest = try JSONDecoder().decode(Manifest.self, from: data)
            } catch {
                throw NetworkTrafficArtifactError.corruptManifest(
                    reason: String(describing: error)
                )
            }
            guard manifest.version == Self.manifestVersion, manifest.trafficID == trafficID else {
                throw NetworkTrafficArtifactError.corruptManifest(reason: "identity-mismatch")
            }
        } else {
            guard createIfMissing else {
                throw NetworkTrafficArtifactError.trafficNotFound(trafficID: trafficID)
            }
            let data: Data
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                data = try encoder.encode(Manifest(
                    version: Self.manifestVersion,
                    trafficID: trafficID
                ))
            } catch {
                throw NetworkTrafficArtifactError.corruptManifest(
                    reason: String(describing: error)
                )
            }
            try performIO(operation: "write-traffic-manifest", url: manifestURL) {
                try data.write(to: manifestURL, options: .atomic)
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: manifestURL.path
                )
            }
        }

        let eventLogURL = directory.appendingPathComponent(Self.eventLogFilename)
        if !FileManager.default.fileExists(atPath: eventLogURL.path) {
            guard createIfMissing else {
                throw NetworkTrafficArtifactError.trafficNotFound(trafficID: trafficID)
            }
            try performIO(operation: "create-event-log", url: eventLogURL) {
                guard FileManager.default.createFile(
                    atPath: eventLogURL.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        }
        try recoverTrailingEventIfNeeded(at: eventLogURL)
        // A restart may repair only an interrupted final append. Corruption in any durable line
        // is terminal and must be surfaced before new events are appended behind it.
        _ = try readEvents(tailLimit: 1)
        _ = try await bodyStore.statistics()
        prepared = true
    }

    func persist(_ observation: NetworkProxyObservation) async throws -> NetworkEvent {
        try await prepare(createIfMissing: true)
        let event: NetworkEvent
        if let capturedBody = observation.capturedBody {
            let reference = try await bodyStore.store(
                capturedBody.data,
                byteCount: capturedBody.byteCount,
                mediaType: capturedBody.mediaType,
                charset: capturedBody.charset,
                contentEncoding: capturedBody.contentEncoding,
                filename: capturedBody.filename
            )
            event = try observation.event.replacingBody(
                try capturedBody.summary(reference: reference)
            )
        } else {
            event = observation.event
        }
        try append(event)
        return event
    }

    func readBody(_ reference: NetworkBodyReference) async throws -> Data {
        try await prepare(createIfMissing: false)
        return try await bodyStore.read(reference)
    }

    func backfill(limit: Int) async throws -> [NetworkEvent] {
        guard (1 ... Self.maximumBackfillEvents).contains(limit) else {
            throw NetworkTrafficArtifactError.invalidBackfillLimit(limit)
        }
        try await prepare(createIfMissing: false)
        return try readEvents(tailLimit: limit)
    }

    func exportHAR() async throws -> Data {
        try await prepare(createIfMissing: false)
        let events = try readEvents(tailLimit: nil)
        var order: [String] = []
        var flows: [String: FoldedFlow] = [:]
        for event in events {
            if flows[event.flowID] == nil { order.append(event.flowID) }
            var flow = flows[event.flowID] ?? FoldedFlow()
            switch event.kind {
            case .request:
                if flow.request == nil { flow.request = event }
            case .response:
                flow.response = event
            case .timing:
                flow.timing = event.timing
            case .error:
                break
            }
            flows[event.flowID] = flow
        }

        var harFlows: [NetworkHARFlow] = []
        for flowID in order {
            guard let flow = flows[flowID], let request = flow.request, let response = flow.response
            else { continue }
            harFlows.append(try await makeHARFlow(
                flowID: flowID,
                request: request,
                response: response,
                timing: flow.timing
            ))
        }
        return try NetworkHARExporter.export(flows: harFlows)
    }

    private func append(_ event: NetworkEvent) throws {
        let eventData: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            eventData = try encoder.encode(event)
        } catch {
            throw NetworkTrafficArtifactError.corruptEventLog(
                line: 0,
                reason: String(describing: error)
            )
        }
        guard eventData.count <= Self.maximumEventBytes else {
            throw NetworkTrafficArtifactError.eventTooLarge(byteCount: eventData.count)
        }
        var line = eventData
        line.append(0x0A)
        let url = directory.appendingPathComponent(Self.eventLogFilename)
        try performIO(operation: "append-event", url: url) {
            let handle = try FileHandle(forWritingTo: url)
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
                try handle.synchronize()
                try handle.close()
            } catch {
                closeBestEffort(handle, operation: "append-event-error")
                throw error
            }
        }
    }

    private func readEvents(tailLimit: Int?) throws -> [NetworkEvent] {
        let url = directory.appendingPathComponent(Self.eventLogFilename)
        return try performIO(operation: "read-events", url: url) {
            let handle = try FileHandle(forReadingFrom: url)
            defer { closeBestEffort(handle, operation: "read-events") }
            let decoder = JSONDecoder()
            var pending = Data()
            var events: [NetworkEvent] = []
            var lineNumber = 0
            var decodedCount = 0
            while let chunk = try handle.read(upToCount: 64 * 1_024), !chunk.isEmpty {
                pending.append(chunk)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[..<newline]
                    pending.removeSubrange(...newline)
                    lineNumber += 1
                    guard !line.isEmpty else {
                        throw NetworkTrafficArtifactError.corruptEventLog(
                            line: lineNumber,
                            reason: "empty-line"
                        )
                    }
                    let event: NetworkEvent
                    do {
                        event = try decoder.decode(NetworkEvent.self, from: Data(line))
                    } catch {
                        throw NetworkTrafficArtifactError.corruptEventLog(
                            line: lineNumber,
                            reason: String(describing: error)
                        )
                    }
                    decodedCount += 1
                    guard tailLimit != nil || decodedCount <= Self.maximumExportEvents else {
                        throw NetworkTrafficArtifactError.tooManyEvents(count: decodedCount)
                    }
                    events.append(event)
                    if let tailLimit, events.count > tailLimit {
                        events.removeFirst(events.count - tailLimit)
                    }
                }
                guard pending.count <= Self.maximumEventBytes else {
                    throw NetworkTrafficArtifactError.eventTooLarge(byteCount: pending.count)
                }
            }
            guard pending.isEmpty else {
                throw NetworkTrafficArtifactError.corruptEventLog(
                    line: lineNumber + 1,
                    reason: "unterminated-event"
                )
            }
            return events
        }
    }

    private func recoverTrailingEventIfNeeded(at url: URL) throws {
        let values: URLResourceValues = try performIO(operation: "inspect-event-log", url: url) {
            try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        }
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let fileSize = values.fileSize, fileSize >= 0
        else {
            throw NetworkTrafficArtifactError.corruptEventLog(line: 0, reason: "invalid-file")
        }
        guard fileSize > 0 else { return }

        let handle: FileHandle = try performIO(operation: "open-event-log-recovery", url: url) {
            try FileHandle(forUpdating: url)
        }
        do {
            try handle.seek(toOffset: UInt64(fileSize - 1))
            if try handle.read(upToCount: 1)?.first == 0x0A {
                try handle.close()
                return
            }

            var searchEnd = fileSize
            var recoveredSize = 0
            while searchEnd > 0 {
                let searchStart = max(0, searchEnd - 64 * 1_024)
                try handle.seek(toOffset: UInt64(searchStart))
                let chunk = try handle.read(upToCount: searchEnd - searchStart) ?? Data()
                if let newline = chunk.lastIndex(of: 0x0A) {
                    recoveredSize = searchStart + chunk.distance(from: chunk.startIndex, to: newline) + 1
                    break
                }
                searchEnd = searchStart
            }
            try handle.truncate(atOffset: UInt64(recoveredSize))
            try handle.synchronize()
            try handle.close()
            logger.debug(
                "Recovered an interrupted Network event-log append",
                [
                    "traffic": .id(trafficID),
                    "discarded.bytes": .public(fileSize - recoveredSize),
                ]
            )
        } catch {
            closeBestEffort(handle, operation: "recover-event-log-error")
            throw NetworkTrafficArtifactError.io(
                operation: "recover-event-log",
                path: url.path,
                description: String(describing: error)
            )
        }
    }

    private func makeHARFlow(
        flowID: String,
        request: NetworkEvent,
        response: NetworkEvent,
        timing: NetworkTiming?
    ) async throws -> NetworkHARFlow {
        guard let method = request.method, let url = request.url, let requestHeaders = request.headers
        else { throw incompleteHAR(flowID: flowID, field: "request") }
        guard let status = response.status, let responseHeaders = response.headers else {
            throw incompleteHAR(flowID: flowID, field: "response")
        }

        let requestBody = try await harBody(request.body, flowID: flowID, side: "request")
        let responseBody = try await harBody(
            response.body,
            flowID: flowID,
            side: "response"
        ) ?? NetworkHARBody(
            data: Data(),
            mediaType: "application/octet-stream"
        )
        let requestMonotonic = request.monotonicNanoseconds
        let responseMonotonic = response.monotonicNanoseconds
        let measuredTotal = timing?.totalMilliseconds ?? {
            guard let requestMonotonic, let responseMonotonic, responseMonotonic >= requestMonotonic
            else { return 0 }
            return Double(responseMonotonic - requestMonotonic) / 1_000_000
        }()
        let upload = timing?.phases.first(where: { $0.kind == .upload })?.durationMilliseconds ?? 0
        let download = timing?.phases.first(where: { $0.kind == .download })?.durationMilliseconds ?? 0
        let explicitWait = timing?.phases.first(where: { $0.kind == .wait })?.durationMilliseconds
        let residualWait = max(0, measuredTotal - upload - download)
        let wait = max(explicitWait ?? 0, residualWait)
        let total = max(measuredTotal, upload + wait + download)
        let truncatedSides = [
            request.body?.truncated == true ? "request" : nil,
            response.body?.truncated == true ? "response" : nil,
        ].compactMap { $0 }

        return NetworkHARFlow(
            flowID: flowID,
            startedDateTime: request.observedAt,
            totalMilliseconds: total,
            request: NetworkHARRequest(
                method: method,
                url: url,
                httpVersion: "HTTP/1.1",
                headers: Self.harHeaders(requestHeaders),
                queryString: Self.harQueryItems(url),
                body: requestBody,
                bodySize: request.body?.byteCount ?? 0
            ),
            response: NetworkHARResponse(
                status: status,
                statusText: response.statusText ?? "",
                httpVersion: "HTTP/1.1",
                headers: Self.harHeaders(responseHeaders),
                body: responseBody,
                redirectURL: responseHeaders["location"]?.first ?? "",
                bodySize: response.body?.byteCount ?? 0
            ),
            timings: NetworkHARTimings(send: upload, wait: wait, receive: download),
            comment: truncatedSides.isEmpty
                ? nil
                : "Trail retained a bounded \(truncatedSides.joined(separator: " and ")) body prefix."
        )
    }

    private func harBody(
        _ summary: NetworkBodySummary?,
        flowID: String,
        side: String
    ) async throws -> NetworkHARBody? {
        guard let summary else { return nil }
        guard let reference = summary.reference else {
            throw NetworkTrafficArtifactError.incompleteHAR(
                flowID: flowID,
                field: "\(side).body.reference"
            )
        }
        let data = try await bodyStore.read(reference)
        return NetworkHARBody(
            data: data,
            mediaType: reference.mediaType ?? "application/octet-stream",
            charset: reference.charset,
            contentEncoding: reference.contentEncoding,
            filename: reference.filename
        )
    }

    private static func harHeaders(_ headers: [String: [String]]) -> [NetworkHARHeader] {
        headers.keys.sorted().flatMap { name in
            (headers[name] ?? []).map { NetworkHARHeader(name: name, value: $0) }
        }
    }

    private static func harQueryItems(_ url: String) -> [NetworkHARQueryItem] {
        URLComponents(string: url)?.queryItems?.map {
            NetworkHARQueryItem(name: $0.name, value: $0.value ?? "")
        } ?? []
    }

    private func incompleteHAR(flowID: String, field: String) -> NetworkTrafficArtifactError {
        .incompleteHAR(flowID: flowID, field: field)
    }

    private func performIO<T>(
        operation: String,
        url: URL,
        _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch let error as NetworkTrafficArtifactError {
            throw error
        } catch {
            throw NetworkTrafficArtifactError.io(
                operation: operation,
                path: url.path,
                description: String(describing: error)
            )
        }
    }

    private func closeBestEffort(_ handle: FileHandle, operation: String) {
        do {
            try handle.close()
        } catch {
            logger.debug(
                "Network traffic file-handle cleanup failed",
                [
                    "traffic": .id(trafficID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                ]
            )
        }
    }
}

private extension NetworkEvent {
    func replacingBody(_ body: NetworkBodySummary) throws -> NetworkEvent {
        switch kind {
        case .request:
            guard let method, let url, let headers else {
                throw NetworkTrafficArtifactError.corruptEventLog(
                    line: 0,
                    reason: "malformed-request"
                )
            }
            return try .request(
                flowID: flowID,
                observedAt: observedAt,
                monotonicNanoseconds: monotonicNanoseconds,
                method: method,
                url: url,
                headers: headers,
                body: body
            )
        case .response:
            guard let status, let headers else {
                throw NetworkTrafficArtifactError.corruptEventLog(
                    line: 0,
                    reason: "malformed-response"
                )
            }
            return try .response(
                flowID: flowID,
                observedAt: observedAt,
                monotonicNanoseconds: monotonicNanoseconds,
                status: status,
                statusText: statusText,
                headers: headers,
                body: body
            )
        case .timing, .error:
            throw NetworkTrafficArtifactError.corruptEventLog(
                line: 0,
                reason: "body-on-non-payload-event"
            )
        }
    }
}
