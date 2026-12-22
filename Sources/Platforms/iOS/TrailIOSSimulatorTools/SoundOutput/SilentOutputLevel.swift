import Darwin

/// What one process plays into Trail's silent output.
struct SilentOutputLevel: Equatable, Sendable {
    let pid: pid_t
    /// 0...1, over the last moment.
    let peak: Double
    /// Seconds since its last audible sample.
    let heardAgo: Double

    /// A process can be several clients of the output at once, and every process that lists the Mac's
    /// devices is one that never plays: those are left out.
    static func byProcess(_ clients: [[String: Double]]) -> [SilentOutputLevel] {
        var levels: [pid_t: SilentOutputLevel] = [:]
        for client in clients {
            guard let pid = client["pid"].map({ pid_t($0) }), let heard = client["heard"] else { continue }
            let peak = client["peak"] ?? 0
            let known = levels[pid]
            levels[pid] = SilentOutputLevel(
                pid: pid, peak: max(peak, known?.peak ?? 0), heardAgo: min(heard, known?.heardAgo ?? heard)
            )
        }
        return levels.values.sorted { $0.pid < $1.pid }
    }
}
