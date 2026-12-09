import Foundation

/// Serializes textual protocol events by their wire sequence before the sole writer mailbox.
///
/// Control and media statistics are independent producers. Their actor calls allocate sequence
/// numbers in order, but the producers can resume and reach the mailbox in the opposite order.
/// This sequencer closes that gap without creating a Task or actor per frame.
actor DaemonScreenStreamOutboundSequencer {
    private struct SequenceEnvelope: Decodable {
        let sequence: UInt64
    }

    private struct PendingText {
        let message: DaemonScreenStreamOutbound
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let mailbox: DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>
    private let onPendingTextSequence: @Sendable (UInt64) -> Void
    private let maximumPendingTextCount = 2
    private var nextTextSequence: UInt64 = 1
    private var inFlightTextSequence: UInt64?
    private var pendingText: [UInt64: PendingText] = [:]

    init(
        mailbox: DaemonScreenStreamOutboundMailbox<DaemonScreenStreamOutbound>,
        onPendingTextSequence: @escaping @Sendable (UInt64) -> Void = { _ in }
    ) {
        self.mailbox = mailbox
        self.onPendingTextSequence = onPendingTextSequence
    }

    func send(_ message: DaemonScreenStreamOutbound) async -> Bool {
        guard case let .text(text, _) = message else {
            return await mailbox.send(message)
        }
        guard let sequence = try? JSONDecoder().decode(
            SequenceEnvelope.self,
            from: Data(text.utf8)
        ).sequence,
            sequence >= nextTextSequence,
            sequence != inFlightTextSequence,
            pendingText[sequence] == nil
        else { return false }

        if sequence != nextTextSequence || inFlightTextSequence != nil {
            guard pendingText.count < maximumPendingTextCount else { return false }
            return await withCheckedContinuation { continuation in
                pendingText[sequence] = PendingText(
                    message: message,
                    continuation: continuation
                )
                onPendingTextSequence(sequence)
            }
        }

        inFlightTextSequence = sequence
        let accepted = await mailbox.send(message)
        inFlightTextSequence = nil
        guard accepted else {
            rejectPendingText()
            return false
        }
        nextTextSequence += 1
        await drainContiguousText()
        return true
    }

    func pendingTextSequences() -> [UInt64] {
        pendingText.keys.sorted()
    }

    /// Releases sequence-gap waiters before aborting the writer handoff.
    func abort() async {
        rejectPendingText()
        await mailbox.abort()
    }

    private func drainContiguousText() async {
        while let pending = pendingText.removeValue(forKey: nextTextSequence) {
            inFlightTextSequence = nextTextSequence
            let accepted = await mailbox.send(pending.message)
            inFlightTextSequence = nil
            pending.continuation.resume(returning: accepted)
            guard accepted else {
                rejectPendingText()
                return
            }
            nextTextSequence += 1
        }
    }

    private func rejectPendingText() {
        let pending = pendingText.values
        pendingText.removeAll()
        for item in pending {
            item.continuation.resume(returning: false)
        }
    }
}
