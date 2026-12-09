import Foundation

/// Reads a React Native app's console through its inspector.
///
/// Enabling the Runtime domain makes the target replay the console messages it buffered since
/// the app started, before answering. So one short session is a backfill, and a long session
/// that skips the replay is a follow. Both own the connection they are given and close it.
public enum ReactNativeConsoleReader {
    /// The buffered console, oldest first, at most the last `limit` entries.
    public static func backfill(_ connection: any CDPSession, limit: Int) async throws -> [LogEntry] {
        await connection.start()
        let stream = await connection.subscribe()
        do {
            let (_, replayed) = try await connection.callMarkingEvents("Runtime.enable")
            var entries: [LogEntry] = []
            if replayed > 0 {
                var events: [CDPEvent] = []
                for await event in stream {
                    events.append(event)
                    if event.sequence >= replayed { break }
                }
                for event in events.suffix(limit * 2) {
                    if let entry = await entry(for: event, previewingWith: connection) { entries.append(entry) }
                }
            }
            await connection.close()
            return Array(entries.suffix(limit))
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Console calls and uncaught exceptions from now on. The stream ends when the session does
    /// (app killed, Metro gone) and closing the subscription closes the session. A session opened
    /// on a relaunched app passes `includeReplay`: its buffer is all news to the follower.
    public static func follow(
        _ connection: any CDPSession,
        includeReplay: Bool = false
    ) async throws -> LogFollowProviderSubscription {
        await connection.start()
        let events = await connection.subscribe()
        let replayed: Int
        do {
            let marked = try await connection.callMarkingEvents("Runtime.enable").eventsBefore
            replayed = includeReplay ? 0 : marked
        } catch {
            await connection.close()
            throw error
        }
        let (stream, continuation) = AsyncThrowingStream<LogFollowProviderEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(LogFollowLimits.maximumBufferedEvents)
        )
        let pump = Task {
            for await event in events where event.sequence > replayed {
                if let entry = await entry(for: event, previewingWith: connection) {
                    continuation.yield(.entry(entry))
                }
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in pump.cancel() }
        return LogFollowProviderSubscription(events: stream) {
            pump.cancel()
            await connection.close()
            continuation.finish()
        }
    }

    /// Replayed console calls carry objects without a `preview`. Their own properties are read
    /// with `Runtime.getProperties`, an inspector read that runs no app code (unlike calling a
    /// function on the object), and written in as the preview the live event would have had.
    static func entry(for event: CDPEvent, previewingWith connection: any CDPSession) async -> LogEntry? {
        guard event.method == "Runtime.consoleAPICalled",
              var params = try? JSONSerialization.jsonObject(with: event.params) as? [String: Any],
              var args = params["args"] as? [[String: Any]],
              args.contains(where: { $0["objectId"] != nil && $0["preview"] == nil })
        else { return entry(for: event) }
        var previewed = 0
        for index in args.indices where previewed < maximumPreviewedObjects {
            guard args[index]["preview"] == nil,
                  args[index]["subtype"] as? String != "error",
                  let objectID = args[index]["objectId"] as? String
            else { continue }
            previewed += 1
            if let preview = await preview(objectID: objectID, of: args[index], connection: connection) {
                args[index]["preview"] = preview
            }
        }
        params["args"] = args
        guard let enriched = try? JSONSerialization.data(withJSONObject: params) else { return entry(for: event) }
        return entry(for: CDPEvent(method: event.method, params: enriched, sequence: event.sequence))
    }

    static let maximumPreviewedObjects = 8
    static let maximumPreviewProperties = 32

    private static func preview(
        objectID: String,
        of object: [String: Any],
        connection: any CDPSession
    ) async -> [String: Any]? {
        struct Params: Encodable, Sendable {
            let objectId: String
            let ownProperties = true
            let generatePreview = false
        }
        do {
            let data = try await connection.call("Runtime.getProperties", params: Params(objectId: objectID))
            let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let properties = (result?["result"] as? [[String: Any]] ?? []).filter { ($0["enumerable"] as? Bool) != false }
            let shown = properties.prefix(maximumPreviewProperties).compactMap { property -> [String: Any]? in
                guard let name = property["name"] as? String, let value = property["value"] as? [String: Any] else { return nil }
                var item: [String: Any] = ["name": name, "type": value["type"] as? String ?? "object"]
                if let subtype = value["subtype"] { item["subtype"] = subtype }
                if let literal = value["value"], !(literal is NSNull) {
                    item["value"] = "\(literal)"
                } else if let description = value["description"] {
                    item["value"] = description
                }
                return item
            }
            var preview: [String: Any] = [
                "type": object["type"] ?? "object",
                "overflow": properties.count > shown.count,
                "properties": shown,
            ]
            if let subtype = object["subtype"] { preview["subtype"] = subtype }
            if let description = object["description"] { preview["description"] = description }
            return preview
        } catch {
            ReactNativeLog.inspector.debug(
                "A replayed console object could not be previewed: \(error: error)"
            )
            return nil
        }
    }

    static func entry(for event: CDPEvent) -> LogEntry? {
        do {
            switch event.method {
            case "Runtime.consoleAPICalled": return try ReactNativeConsoleMapper.consoleCall(event.params)
            case "Runtime.exceptionThrown": return try ReactNativeConsoleMapper.exception(event.params)
            default: return nil
            }
        } catch {
            ReactNativeLog.inspector.debug(
                "Dropped a JavaScript console event that could not be read: \(event.method, privacy: .private) \(error: error)"
            )
            return nil
        }
    }
}
