public actor FakeStageBarrier {
    private var isOpen: Bool
    private var arrivalCount = 0
    private var blocked: [CheckedContinuation<Void, Never>] = []
    private var observers: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []

    public init(open: Bool = true) {
        self.isOpen = open
    }

    public func close() {
        isOpen = false
    }

    public func open() {
        isOpen = true
        let continuations = blocked
        blocked.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    public func arriveAndWait() async {
        arrivalCount += 1
        let readyObservers = observers.filter { $0.count <= arrivalCount }
        observers.removeAll { $0.count <= arrivalCount }
        for observer in readyObservers {
            observer.continuation.resume()
        }

        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            blocked.append(continuation)
        }
    }

    public func waitForArrivals(_ count: Int) async {
        guard arrivalCount < count else { return }
        await withCheckedContinuation { continuation in
            observers.append((count, continuation))
        }
    }

    public var arrivals: Int { arrivalCount }

    func pendingResourceCounts() -> (continuations: Int, observers: Int) {
        (blocked.count, observers.count)
    }
}
