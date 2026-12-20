import Foundation
import TrailClient

// The English text of `trail setup`: one pure function per thing the command prints, fed by the
// daemon's `TrailPlatformSetupSnapshot` (the same document as the Desktop row and the MCP `setup`
// tool). Raw installer codes
// never reach this text; they go to the daemon's debug log.

enum SetupText {
    /// `8.3 GB`, `12 GB`, `512 MB`: decimal units, one decimal only below 10, as Apple sizes downloads.
    static func bytes(_ value: Int64) -> String {
        let gigabytes = Double(value) / 1_000_000_000
        if gigabytes >= 1 {
            return "\(trimmed(gigabytes)) GB"
        }
        let megabytes = Double(value) / 1_000_000
        if megabytes >= 1 {
            return "\(Int(megabytes.rounded())) MB"
        }
        return "\(max(value, 0)) bytes"
    }

    private static func trimmed(_ gigabytes: Double) -> String {
        if gigabytes >= 10 { return String(Int(gigabytes.rounded())) }
        let text = String(format: "%.1f", gigabytes)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// `6 min`, `1 h 10 min`, `under a minute`; nil when no steady rate is known yet.
    static func eta(for job: TrailPlatformSetupJob) -> String? {
        guard let rate = job.bytesPerSecond, rate > 0,
              let total = job.bytesTotal, let done = job.bytesDone
        else { return nil }
        let seconds = max(0, Double(total - done) / rate)
        if seconds < 60 { return "under a minute" }
        let minutes = max(1, Int((seconds / 60).rounded()))
        if minutes < 60 { return "\(minutes) min" }
        let remainder = minutes % 60
        return remainder == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(remainder) min"
    }

    static func platformName(_ platform: DevicePlatform) -> String {
        switch platform {
        case .ios: "iOS"
        case .android: "Android"
        }
    }

    static let xcodeFallback = "You can also get it in Xcode › Settings › Components."

    static func failurePhrase(_ failure: TrailPlatformSetupFailureClass) -> String {
        switch failure {
        case .network: "The download stopped: the connection dropped."
        case .server: "Apple's server returned an error."
        case .timeout: "Apple's server didn't respond."
        case .disk: "Not enough space to install."
        case .tool: "The installer reported an error."
        case .integrity: "The download didn't match its checksum."
        case .unknown: "Something went wrong."
        }
    }

    /// The progress text of a running job: the `downloading` line is `3.2 of 8.3 GB · 6 min`.
    static func progress(of job: TrailPlatformSetupJob, entry: TrailPlatformSetupEntry? = nil) -> String {
        switch job.phase {
        case .preparing:
            return "Contacting Apple…"
        case .downloading:
            guard let done = job.bytesDone else { return "Downloading…" }
            let size: String
            if let total = job.bytesTotal, total > 0 {
                size = "\(bytesWithoutUnitIfShared(done, total: total)) of \(bytes(total))"
            } else {
                size = bytes(done)
            }
            return size + " · " + (eta(for: job) ?? "Estimating…")
        case .waitingNetwork:
            return "Waiting for network."
        case .stalled:
            return "Taking longer than usual."
        case .installing:
            return "Installing…"
        case .creating:
            return "Creating \(entry?.device?.name ?? "the simulator")…"
        case .cancelling:
            return "Cancelling…"
        }
    }

    /// `3.2` when both sides are in GB (so the line reads `3.2 of 8.3 GB`), else the full text.
    private static func bytesWithoutUnitIfShared(_ done: Int64, total: Int64) -> String {
        let doneText = bytes(done)
        let totalText = bytes(total)
        guard let unit = totalText.split(separator: " ").last, doneText.hasSuffix(" \(unit)") else {
            return doneText
        }
        return String(doneText.dropLast(unit.count + 1))
    }

    /// The state of one platform as a single sentence (no platform name).
    static func state(of entry: TrailPlatformSetupEntry, disk: TrailPlatformSetupDisk) -> String {
        if let job = entry.job {
            switch job.outcome {
            case nil:
                return progress(of: job, entry: entry)
            case let .failed(failure)?:
                let phrase = failurePhrase(failure)
                return job.consecutiveFailures >= 2 ? phrase + " " + xcodeFallback : phrase
            case .interrupted?:
                return "Stopped when Trail quit. Starts over."
            case .succeeded?, .cancelled?:
                break
            }
        }
        return stateFromStatus(of: entry, disk: disk)
    }

    private static func stateFromStatus(of entry: TrailPlatformSetupEntry, disk: TrailPlatformSetupDisk) -> String {
        let toolchain = entry.toolchain.map { "\($0.name) \($0.version)" }
        switch entry.status {
        case .checking:
            return "Checking…"
        case .ready:
            var parts: [String] = []
            if let toolchain { parts.append(toolchain) }
            let device = entry.device?.name
            let system = entry.system.map { "\($0.name) \($0.version)" }
            switch (device, system) {
            case let (device?, system?): parts.append("\(device), \(system)")
            case let (device?, nil): parts.append(device)
            case let (nil, system?): parts.append(system)
            case (nil, nil): break
            }
            return parts.isEmpty ? "Ready." : parts.joined(separator: " · ")
        case .unsupported, .needsAction:
            return reasonText(of: entry, toolchain: toolchain, disk: disk)
        }
    }

    private static func reasonText(
        of entry: TrailPlatformSetupEntry,
        toolchain: String?,
        disk: TrailPlatformSetupDisk
    ) -> String {
        switch entry.reason {
        case .xcodeNotInstalled?:
            return "Needs Xcode from the App Store."
        case .xcodeUnsupported?:
            return toolchain.map { "\($0) found. Trail needs Xcode 27." } ?? "Trail needs Xcode 27."
        case .xcodeNeedsFirstLaunch?:
            return toolchain.map { "\($0) needs to finish its setup." } ?? "Xcode needs to finish its setup."
        case .macOSUnsupported?:
            return "This macOS version can't run the Xcode Trail needs."
        case .toolsMissing?:
            return "Needs the Android tools."
        case .toolsOutdated?:
            return "The Android tools need an update."
        case .runtimeMissing?:
            if let shortage = diskShortage(in: entry.plan) {
                return "Needs \(bytes(shortage.need)) free during install. \(bytes(shortage.free)) free."
            }
            let system = entry.system.map { "\($0.name) \($0.version)" }
            let missing = system.map { "\($0) \(simulatorWord(entry.platform))not installed" } ?? "Runtime not installed"
            return [toolchain, missing].compactMap { $0 }.joined(separator: " · ")
        case .deviceMissing?:
            let system = entry.system.map { "\($0.name) \($0.version)" }
            let creates = entry.device.map { "Creates \(article(before: $0.name)) \($0.name)" } ?? "Creates a simulator"
            return [system, creates].compactMap { $0 }.joined(separator: " · ")
        case nil:
            return entry.status == .unsupported ? "Not supported on this Mac." : "Needs setup."
        }
    }

    /// `an iPhone 17 Pro`, `a Pixel 9`.
    private static func article(before name: String) -> String {
        guard let first = name.first?.lowercased() else { return "a" }
        return "aeiou".contains(first) ? "an" : "a"
    }

    private static func simulatorWord(_ platform: DevicePlatform) -> String {
        platform == .ios ? "Simulator " : ""
    }

    private static func diskShortage(in plan: [TrailPlatformSetupStep]) -> (need: Int64, free: Int64)? {
        for step in plan {
            if case let .insufficientDisk(need, free)? = step.blockedBy { return (need, free) }
        }
        return nil
    }

    /// The licenses still to accept, by id.
    static func pendingLicenses(_ entry: TrailPlatformSetupEntry) -> [String] {
        entry.licenses.filter { !$0.accepted }.map(\.id)
    }

    /// `trail setup`: one line per platform, the plan size when something would be downloaded, and
    /// the free disk space.
    static func lines(for snapshot: TrailPlatformSetupSnapshot) -> [String] {
        var lines = snapshot.platforms.map { entry -> String in
            var line = platformName(entry.platform).padding(toLength: 8, withPad: " ", startingAt: 0)
                + state(of: entry, disk: snapshot.disk)
            if entry.job == nil, let size = planSizeText(entry.plan) {
                line += " (\(size))"
            }
            return line
        }
        for entry in snapshot.platforms {
            let pending = pendingLicenses(entry)
            if entry.job == nil, !pending.isEmpty {
                lines.append("\(platformName(entry.platform)) licenses to accept: \(pending.joined(separator: ", ")) "
                    + "(read with `trail setup license \(entry.platform.rawValue) <id>`)")
            }
        }
        for entry in snapshot.platforms {
            lines += componentLines(for: entry)
        }
        lines.append("Free disk space: \(bytes(snapshot.disk.freeBytes)) on \(snapshot.disk.volume)")
        return lines
    }

    /// One line per piece of the platform: `Android platform-tools  37.0.1 · /opt/homebrew/bin/adb`, or
    /// `Android emulator  not installed`. Empty while the platform reports no components.
    static func componentLines(for entry: TrailPlatformSetupEntry) -> [String] {
        let name = platformName(entry.platform)
        return entry.components.map { component in
            let label = "\(name) \(component.id)"
            guard component.installed else { return "\(label)  not installed" }
            let facts = [component.version, component.path].compactMap { $0 }
            return facts.isEmpty ? "\(label)  installed" : "\(label)  " + facts.joined(separator: " · ")
        }
    }

    /// `trail setup catalog <platform>`: the models, then the systems with what each needs.
    static func catalogLines(for entry: TrailPlatformSetupEntry) -> [String] {
        let name = platformName(entry.platform)
        guard let catalog = entry.catalog else {
            return ["No \(name) catalog yet: \(state(of: entry, disk: TrailPlatformSetupDisk(freeBytes: 0, volume: "")))"]
        }
        var lines = ["\(name) models (--model):"]
        lines += catalog.models.map { "  \($0.id)  \($0.name)" }
        let option = entry.platform == .ios ? "--build" : "--api"
        lines.append("\(name) systems (\(option)):")
        lines += catalog.systems.map { system in
            var label = system.build.map { "\($0)  \(system.version)" } ?? system.version
            if let ids = system.modelIDs { label += "  (\(ids.count) of \(catalog.models.count) models: \(ids.joined(separator: ",")))" }
            if system.installed { return "  \(label)  installed" }
            if let reason = system.unsupportedReason { return "  \(label)  unavailable: \(unsupportedText(reason))" }
            return "  \(label)  \(system.downloadBytes.map { "\(bytes($0)) download" } ?? "not installed")"
        }
        return lines
    }

    private static func unsupportedText(_ reason: TrailPlatformSetupReason) -> String {
        switch reason {
        case .xcodeUnsupported: "needs a newer Xcode"
        case .toolsOutdated: "needs newer tools"
        default: reason.rawValue
        }
    }

    /// `8.3 GB download, 12 GB free needed at peak`; nil when the plan downloads nothing.
    static func planSizeText(_ plan: [TrailPlatformSetupStep]) -> String? {
        let download = plan.compactMap(\.downloadBytes).reduce(0, +)
        guard download > 0 else { return nil }
        var text = "\(bytes(download)) download"
        if let peak = plan.compactMap(\.peakDiskBytes).max() {
            text += ", needs \(bytes(peak)) free at peak"
        }
        return text
    }

    /// The final sentence of a finished job.
    static func finished(_ job: TrailPlatformSetupJob, platform: DevicePlatform) -> String {
        switch job.outcome {
        case .succeeded?: "\(platformName(platform)) is ready."
        case .cancelled?: "Cancelled."
        case let .failed(failure)?:
            job.consecutiveFailures >= 2
                ? failurePhrase(failure) + " " + xcodeFallback
                : failurePhrase(failure)
        case .interrupted?: "Stopped when Trail quit. Starts over."
        case nil: progress(of: job)
        }
    }

    /// The `trail observe platformSetup` / `trail setup watch` line.
    static func observeLine(_ snapshot: TrailPlatformSetupSnapshot, prefix: String) -> String {
        let platforms = snapshot.platforms.map {
            "\($0.platform.rawValue)=\(state(of: $0, disk: snapshot.disk))"
        }
        return prefix + " " + platforms.joined(separator: "; ") + "; free=\(SetupText.bytes(snapshot.disk.freeBytes))"
    }
}
