import Foundation

/// Preserves wire sequence when the control reader and event producer resume out of order.
actor DaemonNetworkEventOutboundSequencer {
    typealias Writer = @Sendable (String) async throws -> Void

    private struct Envelope: Decodable {
        let sequence: Int
    }

    private struct Pending {
        let response: DaemonNetworkEventWireResponse
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let writer: Writer
    private let maximumPendingResponses = 8
    private var nextSequence = 1
    private var writingSequence: Int?
    private var pending: [Int: Pending] = [:]
    private var terminal = false

    init(writer: @escaping Writer) {
        self.writer = writer
    }

    func send(_ response: DaemonNetworkEventWireResponse) async throws -> Bool {
        guard !terminal,
              let sequence = try? JSONDecoder().decode(
                  Envelope.self,
                  from: Data(response.text.utf8)
              ).sequence,
              sequence >= nextSequence,
              sequence != writingSequence,
              pending[sequence] == nil
        else { return false }

        if sequence != nextSequence || writingSequence != nil {
            guard pending.count < maximumPendingResponses else { return false }
            return await withCheckedContinuation { continuation in
                pending[sequence] = Pending(response: response, continuation: continuation)
            }
        }

        writingSequence = sequence
        do {
            try await writer(response.text)
        } catch {
            writingSequence = nil
            rejectPending()
            terminal = true
            throw error
        }
        writingSequence = nil
        nextSequence += 1
        if response.terminal {
            terminal = true
            rejectPending()
            return true
        }
        try await drainContiguous()
        return true
    }

    func finish() {
        guard !terminal else { return }
        terminal = true
        rejectPending()
    }

    private func drainContiguous() async throws {
        while let item = pending.removeValue(forKey: nextSequence) {
            writingSequence = nextSequence
            do {
                try await writer(item.response.text)
            } catch {
                writingSequence = nil
                item.continuation.resume(returning: false)
                rejectPending()
                terminal = true
                throw error
            }
            writingSequence = nil
            nextSequence += 1
            item.continuation.resume(returning: true)
            if item.response.terminal {
                terminal = true
                rejectPending()
                return
            }
        }
    }

    private func rejectPending() {
        let abandoned = pending.values
        pending.removeAll(keepingCapacity: false)
        for item in abandoned {
            item.continuation.resume(returning: false)
        }
    }
}
