import SwiftUI
import TrailClient
import TrailMirror

/// What one platform-setup row says and offers, derived from the daemon's `PlatformSetupEntry`.
/// The daemon sends codes, never text: every sentence here is a `platform_setup.*` catalog key
/// (en first, pt-BR from Apple's wording). The same content feeds both densities of the row.
struct PlatformSetupRowContent {
    enum Progress {
        case none
        case determinate(Double)
        case indeterminate
    }

    enum Action: Equatable {
        /// Starts the plan (Get, Update, Create, Try Again).
        case start
        case getXcode
        case updateXcode
        case openXcode
        /// The Xcode download list (developer.apple.com/download).
        case otherXcodeVersions
        case storage
        /// The consumer's own (Set Up on a skipped platform): the row hands it to its `customAction`.
        case custom
    }

    struct Command {
        var title: LocalizedStringResource
        /// The footer's shorter title.
        var compactTitle: LocalizedStringResource?
        var disabled = false
        var action: Action
        /// Whether starting downloads packages (so pending licenses need the consent sheet first);
        /// creating a device from what is installed does not.
        var downloads = true
    }

    /// Names the state, so a change animates without comparing text.
    var identity: String
    var symbol: String
    var tint: Color
    var detail: LocalizedStringResource
    /// A short line in front of the detail ("Emulator · 0.3 of 2.3 GB").
    var lead: LocalizedStringResource?
    /// A second sentence after the detail ("Continues from 1.1 GB.").
    var continuation: LocalizedStringResource?
    var failed = false
    var progress = Progress.none
    var cancellable = false
    var primary: Command?
    /// Offers Storage… next to the primary button (the disk is the problem).
    var storage = false
    /// A secondary line under a failure (not red): the way out that is not Trail's.
    var hint: LocalizedStringResource?
    /// A borderless small button on the hint line ("You can also get it in Xcode." + Open Xcode).
    var hintButton: Action?
    /// A borderless small link after the detail ("Other versions…").
    var detailLink: Action?
    /// The problem is Xcode's (missing, too old, first launch): Settings shows the setup row titled
    /// Xcode in place of the Xcode summary row.
    var isXcodeProblem = false
    /// License ids the next start accepts (the click is the consent); empty when none.
    var licenseIDs: [String] = []
}

extension PlatformSetupRowContent {
    /// Nil when the platform has no row (setup does not apply on this Mac).
    static func make(
        entry: TrailPlatformSetupEntry,
        progress: PlatformSetupController.Progress?
    ) -> PlatformSetupRowContent? {
        Builder(entry: entry, progress: progress).content()
    }
}

private struct Builder {
    let entry: TrailPlatformSetupEntry
    let progress: PlatformSetupController.Progress?

    private var attention: Color { .orange }
    private var isIOS: Bool { entry.platform == .ios }
    private var deviceName: String? { entry.device?.name }
    private var systemLabel: String? { entry.system.map { "\($0.name) \($0.version)" } }
    private var pendingLicenseIDs: [String] { entry.licenses.filter { !$0.accepted }.map(\.id) }
    private var downloadBytes: Int64? {
        let total = entry.plan.compactMap(\.downloadBytes).reduce(0, +)
        return total > 0 ? total : nil
    }
    private var block: TrailPlatformSetupBlock? { entry.plan.compactMap(\.blockedBy).first }

    func content() -> PlatformSetupRowContent? {
        if let job = entry.job {
            if job.outcome == nil { return live(job) }
            if entry.status != .ready {
                switch job.outcome {
                case let .failed(failure): return failed(failure, job: job)
                case .interrupted: return interrupted(job: job)
                case .succeeded, .cancelled, nil: break
                }
            }
        }
        switch entry.status {
        case .unsupported: return nil
        case .checking: return checking
        case .ready: return ready
        case .needsAction: return needsAction()
        }
    }

    // MARK: Resting states

    private var checking: PlatformSetupRowContent {
        .init(identity: "checking", symbol: "circle.dotted", tint: .secondary, detail: "platform_setup.checking")
    }

    private var ready: PlatformSetupRowContent {
        let detail: LocalizedStringResource
        if isIOS, let deviceName, let systemLabel {
            detail = "platform_setup.ready.ios \(deviceName) \(systemLabel)"
        } else if !isIOS, let systemLabel, let deviceName {
            detail = "platform_setup.ready.android \(systemLabel) \(deviceName)"
        } else {
            detail = "platform_setup.ready"
        }
        return .init(identity: "ready", symbol: "trail.success-fill", tint: .green, detail: detail)
    }

    private func needsAction() -> PlatformSetupRowContent? {
        var reason = entry.reason
        switch block {
        case let .toolchain(blocked): reason = blocked
        case let .insufficientDisk(need, free): return diskShort(need: need, free: free)
        case .deviceInUse: if reason == .toolsOutdated { return emulatorInUse }
        case nil: break
        }
        switch reason {
        case .xcodeNotInstalled:
            var content = attentionRow(
                "xcode_not_installed", "platform_setup.xcode_not_installed",
                .init(title: "platform_setup.action.get_xcode", action: .getXcode)
            )
            content.detailLink = .otherXcodeVersions
            return content
        case .xcodeUnsupported:
            let detail: LocalizedStringResource = if let toolchain = entry.toolchain,
                                                     let minimum = toolchain.minimumVersion {
                "platform_setup.xcode_unsupported \(toolchain.version) \(minimum)"
            } else {
                "platform_setup.xcode_unsupported_unknown"
            }
            return attentionRow(
                "xcode_unsupported", detail,
                .init(title: "platform_setup.action.update_xcode", action: .updateXcode)
            )
        case .xcodeNeedsFirstLaunch:
            let detail: LocalizedStringResource = if let toolchain = entry.toolchain {
                "platform_setup.xcode_needs_first_launch \(toolchain.name) \(toolchain.version)"
            } else {
                "platform_setup.xcode_needs_first_launch_unknown"
            }
            return attentionRow(
                "xcode_needs_first_launch", detail,
                .init(title: "platform_setup.action.open_xcode", action: .openXcode)
            )
        case .macOSUnsupported, .appleUSBServiceMissing, .appleUSBServiceStopped, .administratorUnreachable:
            return nil
        case .runtimeMissing:
            return runtimeMissing()
        case .deviceMissing:
            return deviceMissing()
        case .toolsMissing:
            return toolsMissing()
        case .toolsOutdated:
            return toolsOutdated()
        case nil:
            return checking
        }
    }

    private func attentionRow(
        _ identity: String,
        _ detail: LocalizedStringResource,
        _ button: PlatformSetupRowContent.Command
    ) -> PlatformSetupRowContent {
        var content = PlatformSetupRowContent(
            identity: identity, symbol: "trail.alert-fill", tint: attention, detail: detail, primary: button
        )
        content.isXcodeProblem = identity.hasPrefix("xcode_")
        return content
    }

    private func runtimeMissing() -> PlatformSetupRowContent {
        if isIOS {
            let detail: LocalizedStringResource = if let systemLabel {
                "platform_setup.runtime_missing.ios \(systemLabel)"
            } else {
                "platform_setup.runtime_missing.ios_unknown"
            }
            return startRow("runtime_missing", detail, get())
        }
        let detail: LocalizedStringResource = if let systemLabel {
            "platform_setup.runtime_missing.android \(systemLabel)"
        } else {
            "platform_setup.runtime_missing.android_unknown"
        }
        return startRow("runtime_missing", detail, get())
    }

    private func deviceMissing() -> PlatformSetupRowContent {
        let name = deviceName ?? ""
        let detail: LocalizedStringResource
        if let systemLabel, deviceName != nil {
            detail = isIOS
                ? "platform_setup.device_missing.ios \(systemLabel) \(name)"
                : "platform_setup.device_missing.android \(systemLabel) \(name)"
        } else {
            detail = "platform_setup.device_missing.unknown"
        }
        let title: LocalizedStringResource = if deviceName == nil {
            "platform_setup.action.create"
        } else {
            "platform_setup.action.create_device \(name)"
        }
        return startRow(
            "device_missing", detail,
            .init(title: title, compactTitle: "platform_setup.action.create", action: .start, downloads: false)
        )
    }

    private func toolsMissing() -> PlatformSetupRowContent {
        // No SDK at all (platform-tools is in the plan) versus someone else's SDK without an emulator.
        let ownsNothing = entry.plan.contains { $0.component == "platform-tools" }
        if ownsNothing {
            let detail: LocalizedStringResource = if let deviceName {
                "platform_setup.tools_missing \(deviceName)"
            } else {
                "platform_setup.tools_missing_unknown"
            }
            return startRow("tools_missing", detail, get())
        }
        return startRow("tools_missing_sdk", "platform_setup.tools_missing.sdk", get())
    }

    private func toolsOutdated() -> PlatformSetupRowContent {
        let detail: LocalizedStringResource = if let systemLabel {
            "platform_setup.tools_outdated \(systemLabel)"
        } else {
            "platform_setup.tools_outdated_unknown"
        }
        return startRow(
            "tools_outdated", detail,
            get(update: true), symbol: "trail.alert-fill", tint: attention
        )
    }

    private var emulatorInUse: PlatformSetupRowContent {
        var button = get(update: true)
        button.disabled = true
        return .init(
            identity: "device_in_use", symbol: "trail.alert-fill", tint: attention,
            detail: "platform_setup.device_in_use",
            primary: button
        )
    }

    private func diskShort(need: Int64, free: Int64) -> PlatformSetupRowContent {
        var button = get()
        button.disabled = true
        button.compactTitle = "platform_setup.action.storage"
        return .init(
            identity: "disk_short", symbol: "trail.alert-fill", tint: attention,
            detail: "platform_setup.disk_short \(Self.bytes(need)) \(Self.bytes(free))",
            primary: button, storage: true
        )
    }

    // MARK: Failures

    private func failed(_ failure: TrailPlatformSetupFailureClass, job: TrailPlatformSetupJob) -> PlatformSetupRowContent {
        let detail: LocalizedStringResource = switch (failure, isIOS) {
        case (.network, true): "platform_setup.failed.network"
        case (.network, false): "platform_setup.failed.network.android"
        case (.server, true): "platform_setup.failed.server.ios"
        case (.server, false): "platform_setup.failed.server.android"
        case (.timeout, true): "platform_setup.failed.timeout.ios"
        case (.timeout, false): "platform_setup.failed.timeout.android"
        case (.disk, _): "platform_setup.failed.disk"
        case (.integrity, _): "platform_setup.failed.integrity"
        case (.inUse, _): "instance_engine.failed.in_use"
        case (.tool, _), (.unknown, _): "platform_setup.failed.unknown"
        }
        var content = PlatformSetupRowContent(
            identity: "failed.\(failure.rawValue)", symbol: "trail.alert-fill", tint: .red,
            detail: detail, failed: true,
            primary: retry, storage: failure == .disk
        )
        content.continuation = resumeSentence(job: job)
        if isIOS, job.consecutiveFailures >= 2 {
            content.hint = "platform_setup.failed.xcode_fallback"
            content.hintButton = .openXcode
        }
        content.licenseIDs = pendingLicenseIDs
        return content
    }

    private func interrupted(job: TrailPlatformSetupJob) -> PlatformSetupRowContent {
        var content = PlatformSetupRowContent(
            identity: "interrupted", symbol: "trail.alert-fill", tint: attention,
            detail: "platform_setup.interrupted",
            primary: retry
        )
        content.continuation = resumeSentence(job: job) ?? "platform_setup.starts_over"
        content.licenseIDs = pendingLicenseIDs
        return content
    }

    /// "Continues from 1.1 GB." when the run keeps its partial download.
    private func resumeSentence(job: TrailPlatformSetupJob) -> LocalizedStringResource? {
        guard job.resumable, let done = progress?.bytesDone ?? job.bytesDone, done > 0 else { return nil }
        return "platform_setup.continues_from \(Self.bytes(done))"
    }

    private var retry: PlatformSetupRowContent.Command {
        .init(title: "action.retry", action: .start)
    }

    // MARK: A running job

    private func live(_ job: TrailPlatformSetupJob) -> PlatformSetupRowContent {
        let working = "arrow.down.circle.fill"
        func row(
            _ identity: String, _ detail: LocalizedStringResource, _ progress: PlatformSetupRowContent.Progress,
            cancellable: Bool = false, lead: LocalizedStringResource? = nil
        ) -> PlatformSetupRowContent {
            .init(
                identity: identity, symbol: working, tint: .accentColor, detail: detail, lead: lead,
                progress: progress, cancellable: cancellable
            )
        }
        let barProgress: PlatformSetupRowContent.Progress = if let fraction = progress?.fraction {
            .determinate(fraction)
        } else {
            .indeterminate
        }
        switch job.phase {
        case .preparing:
            return row(
                "preparing", isIOS ? "platform_setup.preparing.ios" : "platform_setup.preparing.android",
                .indeterminate, cancellable: true
            )
        case .downloading:
            return downloading(job)
        case .waitingNetwork:
            return row(
                "waiting_network", "platform_setup.waiting_network",
                barProgress, cancellable: true
            )
        case .stalled:
            return row(
                "stalled", "platform_setup.stalled",
                barProgress, cancellable: true
            )
        case .installing:
            let image = entry.plan.first { $0.kind == .install }?.component?.hasPrefix("system-images") == true
            return row("installing", image ? "platform_setup.installing.image" : "platform_setup.installing", .indeterminate)
        case .creating:
            let detail: LocalizedStringResource = if let deviceName {
                "platform_setup.creating \(deviceName)"
            } else {
                "platform_setup.creating_unknown"
            }
            return row("creating", detail, .indeterminate)
        case .cancelling:
            return row("cancelling", "platform_setup.cancelling", .indeterminate)
        }
    }

    private func downloading(_ job: TrailPlatformSetupJob) -> PlatformSetupRowContent {
        var lead: LocalizedStringResource?
        if !isIOS, let component = entry.plan.first(where: { $0.kind == .download })?.component {
            lead = Self.componentName(component)
        }
        var content = PlatformSetupRowContent(
            identity: "downloading", symbol: "arrow.down.circle.fill", tint: .accentColor,
            detail: "platform_setup.estimating", lead: lead, progress: .indeterminate, cancellable: true
        )
        guard let total = job.bytesTotal, total > 0, let done = progress?.bytesDone ?? job.bytesDone else {
            return content
        }
        let fraction = progress?.fraction ?? min(1, max(0, Double(done) / Double(total)))
        content.progress = .determinate(fraction)
        // The estimate waits for a steady rate; until then it says so.
        if let rate = job.bytesPerSecond, rate > 0 {
            let doneText = Self.bytesAlike(done, like: total)
            let remaining = Self.duration(seconds: Double(max(0, total - done)) / rate)
            content.detail = "platform_setup.progress_eta \(doneText) \(Self.bytes(total)) \(remaining)"
        }
        return content
    }

    // MARK: Pieces

    private func get(update: Bool = false) -> PlatformSetupRowContent.Command {
        let size = downloadBytes.map(Self.bytes)
        let title: LocalizedStringResource
        switch (update, size) {
        case let (false, size?): title = "platform_setup.action.get_size \(size)"
        case (false, nil): title = "platform_setup.action.get"
        case let (true, size?): title = "platform_setup.action.update_size \(size)"
        case (true, nil): title = "platform_setup.action.update"
        }
        return .init(
            title: title, compactTitle: update ? "platform_setup.action.update" : "platform_setup.action.get",
            action: .start
        )
    }

    private func startRow(
        _ identity: String,
        _ detail: LocalizedStringResource,
        _ button: PlatformSetupRowContent.Command,
        symbol: String = "circle",
        tint: Color = .secondary
    ) -> PlatformSetupRowContent {
        var content = PlatformSetupRowContent(
            identity: identity, symbol: symbol, tint: tint, detail: detail, primary: button
        )
        content.licenseIDs = pendingLicenseIDs
        return content
    }

    private static func componentName(_ component: String) -> LocalizedStringResource? {
        if component.hasPrefix("system-images") { return "platform_setup.component.system_image" }
        if component == "emulator" { return "platform_setup.component.emulator" }
        if component == "platform-tools" { return "platform_setup.component.platform_tools" }
        return nil
    }

    // MARK: Numbers

    private static func bytes(_ count: Int64) -> String {
        count.formatted(.byteCount(style: .file))
    }

    /// `count` in the unit `reference` reads best in, so "3.2 of 8.3 GB" shares one unit.
    private static func bytesAlike(_ count: Int64, like reference: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.includesUnit = false
        formatter.allowedUnits = reference >= 1_000_000_000 ? .useGB : reference >= 1_000_000 ? .useMB : .useKB
        return formatter.string(fromByteCount: count)
    }

    private static func duration(seconds: Double) -> String {
        Duration.seconds(max(60, seconds.rounded(.up)))
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2))
    }
}
