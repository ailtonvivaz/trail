import Foundation
import SwiftUI
import TrailClient

public enum ScreenKeyboardInput: Hashable, Sendable {
    case text(String)
    case key(InputKey)

    public var utf8ByteCount: Int {
        if case let .text(text) = self { return text.utf8.count }
        return 0
    }
}

public enum ScreenKeyboardInputMapper {
    public static func input(
        key: KeyEquivalent,
        characters: String,
        modifiers: EventModifiers
    ) -> ScreenKeyboardInput? {
        guard modifiers.intersection([.command, .control]).isEmpty else { return nil }

        // The Mac's Delete (backspace) key arrives as U+007F (`NSDeleteCharacter`), which SwiftUI names
        // `.deleteForward`; forward delete (fn-Delete) arrives as U+F728 (`NSDeleteFunctionKey`). Decide by
        // the characters the key produced, as AppKit does.
        if characters == "\u{7F}" || characters == "\u{8}" { return .key(.deleteBackward) }

        let physicalKey: InputKey? = switch key {
        case .return: .return
        case .delete: .deleteBackward
        case .tab: .tab
        case .escape: .escape
        case .space: .space
        case .upArrow: .arrowUp
        case .downArrow: .arrowDown
        case .leftArrow: .arrowLeft
        case .rightArrow: .arrowRight
        // The protocol has no forward-delete, Home/End, Page Up/Down, or Clear key.
        // Leave those events with the host instead of approximating them as text.
        default: nil
        }
        if let physicalKey { return .key(physicalKey) }

        // AppKit reports a function key (forward delete, Home, End, Page Up/Down, F1…) as a scalar in its
        // private range U+F700–U+F8FF: not a control character, and never text to type on the device.
        guard !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({
                  !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
              })
        else { return nil }
        return .text(characters)
    }
}

/// Serializes physical keyboard input into bounded, ordered batches. Adjacent text received while
/// a send is in flight is coalesced, while device keys remain discrete and ordered.
@MainActor
public final class ScreenTextPump {
    public nonisolated static let maximumBufferedUTF8Bytes = 16 * 1_024
    public nonisolated static let maximumQueuedInputs = 256

    public typealias Sender = @MainActor (ScreenKeyboardInput) async throws -> Void
    public typealias FailureHandler = @MainActor (any Error) -> Void

    private struct Batch {
        let input: ScreenKeyboardInput
        let sender: Sender
        let failureHandler: FailureHandler
    }

    private struct Pending {
        var input: ScreenKeyboardInput
        public var utf8ByteCount: Int
        let sender: Sender
        let failureHandler: FailureHandler
    }

    private let maximumBufferedUTF8Bytes: Int
    private let maximumQueuedInputs: Int
    private var pending: [Pending] = []
    private var inFlightUTF8ByteCount = 0
    private var inFlightInputCount = 0
    private var drainTask: Task<Void, Never>?

    public private(set) var isAccepting = false
    public var isActive: Bool { drainTask != nil }
    public var bufferedUTF8ByteCount: Int {
        inFlightUTF8ByteCount + pending.reduce(0) { $0 + $1.utf8ByteCount }
    }
    public var queuedInputCount: Int { inFlightInputCount + pending.count }

    public init(
        maximumBufferedUTF8Bytes: Int = ScreenTextPump.maximumBufferedUTF8Bytes,
        maximumQueuedInputs: Int = ScreenTextPump.maximumQueuedInputs
    ) {
        self.maximumBufferedUTF8Bytes = max(1, maximumBufferedUTF8Bytes)
        self.maximumQueuedInputs = max(1, maximumQueuedInputs)
    }

    public func activate() {
        guard drainTask == nil else { return }
        isAccepting = true
    }

    @discardableResult
    public func enqueue(
        _ input: ScreenKeyboardInput,
        sender: @escaping Sender,
        onFailure: @escaping FailureHandler
    ) -> Bool {
        guard isAccepting else { return false }
        let byteCount = input.utf8ByteCount
        guard byteCount <= maximumBufferedUTF8Bytes - bufferedUTF8ByteCount else {
            return false
        }

        if case let .text(text) = input,
           !text.isEmpty,
           var last = pending.last,
           case let .text(existing) = last.input
        {
            last.input = .text(existing + text)
            last.utf8ByteCount += byteCount
            pending[pending.count - 1] = last
        } else {
            guard queuedInputCount < maximumQueuedInputs else { return false }
            if case let .text(text) = input, text.isEmpty { return false }
            pending.append(Pending(
                input: input,
                utf8ByteCount: byteCount,
                sender: sender,
                failureHandler: onFailure
            ))
        }
        scheduleDrain()
        return true
    }

    public func cancel() {
        isAccepting = false
        pending.removeAll(keepingCapacity: true)
    }

    public func cancelAndWait() async {
        cancel()
        let task = drainTask
        await task?.value
    }

    private func scheduleDrain() {
        guard drainTask == nil else { return }
        drainTask = Task { [weak self] in
            await self?.drain()
        }
    }

    private func drain() async {
        while let batch = takePendingBatch() {
            do {
                try await batch.sender(batch.input)
                inFlightUTF8ByteCount = 0
                inFlightInputCount = 0
            } catch {
                inFlightUTF8ByteCount = 0
                inFlightInputCount = 0
                pending.removeAll(keepingCapacity: true)
                isAccepting = false
                drainTask = nil
                batch.failureHandler(error)
                return
            }
        }
        drainTask = nil
    }

    private func takePendingBatch() -> Batch? {
        guard !pending.isEmpty else { return nil }
        let next = pending.removeFirst()
        inFlightUTF8ByteCount = next.utf8ByteCount
        inFlightInputCount = 1
        return Batch(
            input: next.input,
            sender: next.sender,
            failureHandler: next.failureHandler
        )
    }
}
