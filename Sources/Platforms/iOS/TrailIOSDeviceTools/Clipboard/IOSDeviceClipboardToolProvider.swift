import Foundation
import TrailIOSDevice
import TrailRuntime
import TrailTools

/// The clipboard of a physical iPhone, over the pasteboard service.
/// - Read: the text the pasteboard holds inline. Text the device promised but did not inline (too large, or its
///   app has not produced it) is told, never resolved: resolving asks the owning app to render the data and can
///   stall on a backgrounded one. A pasteboard with no text (empty, or an image) reads as empty text.
/// - Write: needs a confirmation (once per Session); the text the device had is written to the
///   restore ledger BEFORE the first write and put back at the end of the Session. The service can only set text,
///   so non-text content (an image, a promised item) cannot be put back: the confirmation says so.
/// - Observe: the service's `AUTONOTIFY` push as a "read again" signal.
extension IOSDeviceToolsProvider: ClipboardChangeObserving {
    public func readClipboard(for context: ToolSessionContext) async throws -> String {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .clipboard,
            operation: "read",
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.readClipboardText(connection: connection)
        }
    }

    public func writeClipboard(_ text: String, for context: ToolSessionContext) async throws {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        let changeGuard = IOSDeviceSessionChangeGuard(access: context.access)
        try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .clipboard,
            operation: "write",
            missing: .osVersion,
            kind: .change
        ) { connection in
            try await Self.writeClipboardText(text, connection: connection, changeGuard: changeGuard)
        }
    }

    public func clipboardChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void> {
        try Task.checkCancellation()
        try requireIOSDevice(context)
        return try await IOSDeviceToolCall.run(
            context,
            as: (any IOSDeviceStateToolsConnection).self,
            capability: .clipboard,
            operation: "observe",
            missing: .osVersion,
            kind: .read
        ) { connection in
            try await Self.openClipboardChanges(connection: connection)
        }
    }

    // MARK: Steps (take the connection and the guard, not the Session: tested with fakes)

    static func readClipboardText(connection: any IOSDeviceStateToolsConnection) async throws -> String {
        let snapshot = try await connection.clipboardServices().readClipboard()
        if let text = snapshot.text { return text }
        if snapshot.textPromised {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The clipboard text is held by its app and was not shared with Trail yet.",
                retryable: true,
                details: [
                    .init(key: "capability", value: ToolCapabilityID.clipboard.rawValue),
                    .init(key: "reason", value: "ios_device_clipboard_text_promised"),
                ]
            )
        }
        return ""
    }

    static func writeClipboardText(
        _ text: String,
        connection: any IOSDeviceStateToolsConnection,
        changeGuard: any IOSDeviceChangeGuarding
    ) async throws {
        let services = try connection.clipboardServices()
        // What the device holds now: the original to put back, and whether anything of it cannot come back.
        let before = try await services.readClipboard()
        var summary = "Replaces the clipboard of this iPhone with new text until the Session ends; Trail then puts "
            + "the previous text back."
        if before.hasContentTextCannotRestore {
            summary += " The clipboard also holds content that is not text, which Trail cannot put back."
        }
        try await changeGuard.confirm(ConfirmationRequest(effect: .clipboardWrite, summary: summary))
        try await changeGuard.recordRestore(.clipboardText, original: IOSDeviceClipboardRestore(text: before.text))
        try await services.writeClipboardText(text)
    }

    static func openClipboardChanges(
        connection: any IOSDeviceStateToolsConnection
    ) async throws -> AsyncStream<Void> {
        let services = try connection.clipboardServices()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let channel = try await services.openClipboardChanges { event in
            switch event {
            case .element:
                continuation.yield()
            case .ended:
                continuation.finish()
            case let .issue(detail):
                IOSDeviceToolsLog.state.debug(
                    "an unreadable clipboard change event",
                    ["detail": .private(detail)]
                )
            }
        }
        continuation.onTermination = { _ in
            Task {
                do {
                    try await channel.close()
                } catch {
                    IOSDeviceToolsLog.state.debug(
                        "the clipboard change channel did not close cleanly",
                        ["error.type": .type(of: error), "error": .error(error)]
                    )
                }
            }
        }
        return stream
    }
}
