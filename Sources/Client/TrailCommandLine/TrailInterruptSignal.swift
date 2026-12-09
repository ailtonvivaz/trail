import Dispatch

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

#if canImport(Darwin) || canImport(Glibc)
final class TrailInterruptSignal: @unchecked Sendable {
    static let shared = TrailInterruptSignal()

    private let stream: AsyncStream<Void>
    private let source: DispatchSourceSignal

    private init() {
        let (stream, continuation) = AsyncStream<Void>.makeStream(
            bufferingPolicy: .bufferingNewest(1)
        )
        self.stream = stream

#if canImport(Darwin)
        _ = Darwin.signal(SIGINT, SIG_IGN)
#elseif canImport(Glibc)
        _ = Glibc.signal(SIGINT, SIG_IGN)
#endif
        source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            continuation.yield(())
        }
        source.resume()
    }

    func wait() async {
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}
#else
final class TrailInterruptSignal: Sendable {
    static let shared = TrailInterruptSignal()
    private let stream = AsyncStream<Void> { _ in }

    private init() {}

    func wait() async {
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
    }
}
#endif
