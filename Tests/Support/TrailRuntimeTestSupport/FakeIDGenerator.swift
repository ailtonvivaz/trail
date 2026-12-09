import Synchronization
import TrailRuntime

public final class FakeIDGenerator: RuntimeIDGenerator, Sendable {
    private let sequence = Mutex<UInt64>(0)

    public init() {}

    public func makeID(prefix: String) -> String {
        sequence.withLock { value in
            value &+= 1
            return "\(prefix)-\(value)"
        }
    }
}
