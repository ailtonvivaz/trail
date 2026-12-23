import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailIOSSimulator

private let systemInput = "__sim__hostUseSystemDefaultDeviceUID"

@Suite("Simulator audio input", .timeLimit(.minutes(1)))
struct IOSSimulatorAudioRouteTests {
    @Suite("read")
    struct Read {
        @Test("The guest selection and the effective Mac input are distinct", arguments: [
            ("input-a", false),
            (systemInput, true),
        ])
        func selection(input: String, follows: Bool) async throws {
            let port = FakeAudioPort(input: input)
            let route = IOSSimulatorAudioRoute { port }

            let result = try await route.read()

            #expect(result == .init(inputUID: input, defaultInputUID: "input-b"))
            #expect(result.followsSystemDefault == follows)
            #expect(try await !route.ownsSelection())
            #expect(port.writes == [])
            #expect(!port.observing)
        }

        @Test("Failure to resolve the audio port reaches the caller")
        func unavailable() async {
            let error = TrailError(code: .capabilityUnavailable, message: "Missing audio port.")
            let route = IOSSimulatorAudioRoute { throw error }
            await #expect(throws: error) { try await route.read() }
        }
    }

    @Suite("selectHost")
    struct SelectHost {
        @Test("A pin to today's default still switches to System and a retry keeps the original pin")
        func pinnedDefault() async throws {
            let port = FakeAudioPort(input: "input-b")
            let route = IOSSimulatorAudioRoute { port }
            let first = try await route.selectHost()
            let second = try await route.selectHost()

            #expect(first == .init(inputUID: systemInput, defaultInputUID: "input-b"))
            #expect(second == first)
            #expect(port.writes == [systemInput])
            #expect(try await route.restore())
            #expect(port.writes == [systemInput, "input-b"])
        }

        @Test("A later choice of a device keeps the original input for restore")
        func retarget() async throws {
            let port = FakeAudioPort(input: "input-a")
            let route = IOSSimulatorAudioRoute { port }
            _ = try await route.selectHost()
            let virtual = try await route.select(.device(uid: "trail"))

            #expect(virtual.inputUID == "trail")
            #expect(try await route.ownsSelection())
            #expect(try await route.restore())
            #expect(port.writes == [systemInput, "trail", "input-a"])
        }

        @Test("A device the simulator does not offer puts the guest's input back")
        func substituted() async throws {
            let port = FakeAudioPort(input: "input-a")
            let route = IOSSimulatorAudioRoute { port }
            port.next = .substituted

            let error = await #expect(throws: TrailError.self) { try await route.select(.device(uid: "trail")) }
            #expect(error?.code == .capabilityUnavailable)
            #expect(error?.details.contains { $0.value == IOSSimulatorAudioRoute.inputNotOffered } == true)
            #expect(port.read().input == "input-a")
            #expect(port.writes == ["trail", "input-a"])
            #expect(try await !route.restore())
            #expect(port.writes == ["trail", "input-a"])
            #expect(!port.observing)
        }

        @Test("A device needs no default input on the Mac")
        func deviceWithoutDefault() async throws {
            let port = FakeAudioPort(input: "input-a", defaultInput: nil)
            let route = IOSSimulatorAudioRoute { port }
            let selection = try await route.select(.device(uid: "trail"))

            #expect(selection == .init(inputUID: "trail", defaultInputUID: nil))
            port.replace(input: "input-c", defaultInput: nil)
            #expect(try await !route.ownsSelection())
            #expect(try await !route.restore())
            #expect(port.writes == ["trail"])
        }

        @Test("System needs no writes and observes the Mac input until release")
        func alreadyFollowing() async throws {
            let port = FakeAudioPort(input: systemInput)
            let route = IOSSimulatorAudioRoute { port }

            try await confirmation("The input changed once") { changed in
                _ = try await route.selectHost { changed() }
                port.replace(input: systemInput, defaultInput: "input-c")
                let current = try await route.read()
                #expect(current == .init(inputUID: systemInput, defaultInputUID: "input-c"))
                #expect(try await !route.restore())
                port.replace(input: "input-a")
            }
            #expect(port.writes == [])
            #expect(!port.observing)
        }

        @Test("An unresolved Mac input fails before writing", arguments: [nil, "", systemInput] as [String?])
        func missingDefault(_ uid: String?) async throws {
            let port = FakeAudioPort(defaultInput: uid)
            let route = IOSSimulatorAudioRoute { port }

            let error = await #expect(throws: TrailError.self) { try await route.selectHost() }
            #expect(error?.code == .capabilityUnavailable)
            #expect(try await !route.restore())
            #expect(port.writes == [])
            #expect(!port.observing)
        }

        @Test("The native reply cannot substitute for reading back the input")
        func mismatch() async throws {
            let port = FakeAudioPort()
            port.next = .ignored
            let route = IOSSimulatorAudioRoute { port }

            let error = await #expect(throws: TrailError.self) { try await route.selectHost() }
            #expect(error?.code == .deviceChanged)
            #expect(port.writes == [systemInput])
            #expect(try await !route.restore())
            #expect(port.writes == [systemInput])
        }

        @Test("The output may be routed while the input changes")
        func outputChangesToo() async throws {
            let port = FakeAudioPort()
            port.next = .changedOutput
            let route = IOSSimulatorAudioRoute { port }

            _ = try await route.selectHost()
            #expect(port.read().input == systemInput)
            #expect(try await route.restore())
            #expect(port.writes == [systemInput, "input-a"])
        }

        @Test("A missing reply respects cancellation and the deadline", arguments: [false, true])
        func interrupted(cancel: Bool) async throws {
            let port = FakeAudioPort()
            port.next = .deferred
            let clock = FakeRuntimeClock()
            let route = IOSSimulatorAudioRoute(
                deadlineSleep: { try await clock.sleep(untilMonotonicNanoseconds: clock.now() + $0) },
                open: { port }
            )
            let task = Task { try await route.selectHost() }
            var replies = port.pending.stream.makeAsyncIterator()
            let reply = try #require(await replies.next())

            if cancel {
                task.cancel()
                await #expect(throws: CancellationError.self) { try await task.value }
            } else {
                await clock.advance(toSleepUntil: 4_000_000_000)
                let error = await #expect(throws: TrailError.self) { try await task.value }
                #expect(error?.code == .timeout)
            }
            reply(.success(()))
            #expect(try await route.restore())
            #expect(port.writes == [systemInput, "input-a"])
            #expect(!port.observing)
        }
    }

    @Suite("restore")
    struct Restore {
        @Test("A later external choice wins even if the user switches back to System", arguments: [false, true])
        func externalChange(switchBack: Bool) async throws {
            let port = FakeAudioPort()
            let route = IOSSimulatorAudioRoute { port }
            _ = try await route.selectHost()
            port.replace(input: "input-c")
            if switchBack { port.replace(input: systemInput) }

            #expect(try await !route.ownsSelection())
            #expect(try await !route.restore())
            #expect(port.writes == [systemInput])
            #expect(!port.observing)
        }

        @Test("An unavailable default does not prevent restoring a fixed device")
        func defaultRemoved() async throws {
            let port = FakeAudioPort()
            let route = IOSSimulatorAudioRoute { port }
            _ = try await route.selectHost()
            port.replace(input: systemInput, defaultInput: nil)

            #expect(try await route.ownsSelection())
            #expect(try await route.restore())
            #expect(port.writes == [systemInput, "input-a"])
            #expect(!port.observing)
        }

        @Test("Failed restoration retains the original input for one retry")
        func retry() async throws {
            let port = FakeAudioPort()
            let route = IOSSimulatorAudioRoute { port }
            _ = try await route.selectHost()
            port.next = .failure

            await #expect(throws: FakeAudioPort.failure) { try await route.restore() }
            #expect(port.observing)
            #expect(try await route.restore())
            #expect(try await !route.restore())
            #expect(port.writes == [systemInput, "input-a", "input-a"])
            #expect(!port.observing)
        }

        @Test("An outside choice while restoration is pending cancels the retry")
        func supersededRetry() async throws {
            let port = FakeAudioPort()
            let route = IOSSimulatorAudioRoute { port }
            _ = try await route.selectHost()
            port.next = .failure
            await #expect(throws: FakeAudioPort.failure) { try await route.restore() }

            port.replace(input: "input-c")
            port.replace(input: systemInput, defaultInput: nil)

            #expect(try await !route.ownsSelection())
            #expect(try await !route.restore())
            #expect(port.writes == [systemInput, "input-a"])
            #expect(!port.observing)
        }

        @Test("The route's own restoration does not report an outside change")
        func ownRestore() async throws {
            let port = FakeAudioPort()
            let route = IOSSimulatorAudioRoute { port }
            try await confirmation("External choice", expectedCount: 0) { changed in
                _ = try await route.selectHost { changed() }
                port.next = .notify
                #expect(try await route.restore())
            }
            #expect(port.writes == [systemInput, "input-a"])
        }

        @Test("Off before a cancelled write takes effect restores only the original claim", arguments: [false, true])
        func lateSelection(superseded: Bool) async throws {
            let port = FakeAudioPort()
            port.next = .delayedWrite
            let route = IOSSimulatorAudioRoute { port }
            let task = Task { try await route.selectHost() }
            var replies = port.pending.stream.makeAsyncIterator()
            let reply = try #require(await replies.next())
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            let error = await #expect(throws: TrailError.self) { try await route.restore() }
            #expect(error?.code == .actionOutcomeUnknown)
            #expect(port.observing)
            if superseded {
                port.replace(input: "input-c")
                port.replace(input: systemInput)
            }
            reply(.success(()))
            var released = port.released.stream.makeAsyncIterator()
            _ = await released.next()

            #expect(port.writes == (superseded ? [systemInput] : [systemInput, "input-a"]))
            #expect(!port.observing)
        }

        @Test("A second write waits for the pending selection to finish")
        func inFlight() async throws {
            let port = FakeAudioPort()
            port.next = .deferred
            let route = IOSSimulatorAudioRoute { port }
            let task = Task { try await route.selectHost() }
            var replies = port.pending.stream.makeAsyncIterator()
            let reply = try #require(await replies.next())

            let error = await #expect(throws: TrailError.self) { try await route.restore() }
            #expect(error?.code == .actionOutcomeUnknown)
            #expect(port.writes == [systemInput])
            reply(.success(()))
            _ = try await task.value
            var released = port.released.stream.makeAsyncIterator()
            _ = await released.next()
            #expect(try await !route.restore())
            #expect(port.writes == [systemInput, "input-a"])
        }
    }
}

final class FakeAudioPort: IOSSimulatorAudioPort, Sendable {
    typealias Completion = @Sendable (Result<Void, TrailError>) -> Void
    enum Reply: Sendable { case success, failure, ignored, changedOutput, deferred, delayedWrite, notify, substituted }

    static let failure = TrailError(code: .deviceNotReady, message: "Audio input unavailable.")
    let pending = AsyncStream<Completion>.makeStream()
    let released = AsyncStream<Void>.makeStream()

    private struct State {
        var audio: IOSSimulatorAudioState
        var next = Reply.success
        var writes: [String] = []
        var observer: (@Sendable (String?) -> Void)?
    }

    private let state: Mutex<State>

    init(input: String = "input-a", defaultInput: String? = "input-b") {
        state = Mutex(State(audio: .init(input: input, output: "output", defaultInput: defaultInput)))
    }

    var writes: [String] { state.withLock { $0.writes } }
    var observing: Bool { state.withLock { $0.observer != nil } }
    var next: Reply {
        get { state.withLock { $0.next } }
        set { state.withLock { $0.next = newValue } }
    }

    func read() -> IOSSimulatorAudioState { state.withLock { $0.audio } }
    func observe(_ onChange: @escaping @Sendable (String?) -> Void) { state.withLock { $0.observer = onChange } }
    func stopObserving() {
        state.withLock { $0.observer = nil }
        released.continuation.yield()
    }

    func replace(input: String, defaultInput: String? = "input-b") {
        let notify = state.withLock { current in
            current.audio = .init(input: input, output: current.audio.output, defaultInput: defaultInput)
            return current.observer
        }
        notify?(input)
    }

    func routeInput(to uid: String, queue: DispatchQueue, completion: @escaping Completion) {
        let reply = state.withLock { current in
            current.writes.append(uid)
            let reply = current.next
            current.next = .success
            if reply != .ignored, reply != .failure, reply != .delayedWrite {
                current.audio = .init(
                    input: reply == .substituted ? "mac-microphone" : uid, output: reply == .changedOutput ? "other" : current.audio.output,
                    defaultInput: current.audio.defaultInput
                )
            }
            return reply
        }
        switch reply {
        case .deferred: pending.continuation.yield(completion)
        case .delayedWrite:
            pending.continuation.yield { [self] result in
                if case .success = result { replace(input: uid) }
                completion(result)
            }
        case .notify:
            replace(input: uid)
            completion(.success(()))
        case .failure: completion(.failure(Self.failure))
        default: completion(.success(()))
        }
    }
}
