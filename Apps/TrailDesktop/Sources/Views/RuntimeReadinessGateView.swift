import AppKit
import SwiftUI
import TrailInstallation

struct RuntimeReadinessGateView: View {
    let controller: DesktopRuntimeOperabilityController
    let perform: (DesktopRuntimeRecoveryAction) -> Void

    @ViewBuilder
    var body: some View {
        switch controller.phase {
        case .idle, .probing:
            ContentUnavailableView {
                Label("runtime.gate.checking_title", systemImage: "waveform.path.ecg")
            } actions: {
                ProgressView()
                    .controlSize(.small)
            }
        case let .retrying(retry):
            ContentUnavailableView {
                Label("runtime.gate.retrying_title", systemImage: "arrow.clockwise.circle")
            } description: {
                VStack(spacing: 6) {
                    Text(retry.error.localizationKey)
                    Text("runtime.retry.next_attempt \(Text(retry.retryAt, style: .timer)) \(retry.attempt)")
                        .monospacedDigit()
                }
            } actions: {
                recoveryButton(.retryBootstrap)
            }
        case let .failed(error) where error.newerTrail != nil:
            newerTrail(error.newerTrail!)
        case let .failed(error):
            ContentUnavailableView {
                Label("runtime.gate.failed_title", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error.localizationKey)
            } actions: {
                recoveryButton(.retryBootstrap)
                recoveryButton(.reprobe)
            }
        case .ready where controller.requiresConfiguration:
            ContentUnavailableView {
                Label("runtime.gate.configuration_title", systemImage: "wrench.and.screwdriver")
            } description: {
                VStack(spacing: 6) {
                    Text("runtime.gate.configuration_description")
                    ForEach(controller.notConfiguredPlatforms) { setup in
                        Text(setup.reason.localizedGuidance)
                    }
                }
            } actions: {
                recoveryButton(.reprobe)
            }
        case .ready:
            ContentUnavailableView {
                Label("runtime.gate.blocked_title", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text("runtime.gate.blocked_description")
            } actions: {
                recoveryButton(.reprobe)
            }
        }
    }

    /// A newer Trail owns the daemon: this Trail stops, says what runs where and how to update. No
    /// take over: the newer Trail keeps the daemon. The registry changing connects again by itself.
    private func newerTrail(_ info: NewerTrailInfo) -> some View {
        ContentUnavailableView {
            Label("runtime.gate.newer_title", systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 6) {
                Text(verbatim: info.runningLine)
                Text("runtime.gate.newer_description \(info.clientVersion)")
                if info.isHomebrew {
                    Text(verbatim: info.remedy)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        } actions: {
            NewerTrailUpdateButton(info: info)
                .buttonStyle(.borderedProminent)
            recoveryButton(.retryBootstrap, title: "runtime.action.try_again", systemImage: "arrow.clockwise")
        }
    }

    private func recoveryButton(
        _ action: DesktopRuntimeRecoveryAction,
        title: LocalizedStringResource,
        systemImage: String
    ) -> some View {
        Button {
            perform(action)
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        }
    }

    private func recoveryButton(_ action: DesktopRuntimeRecoveryAction) -> some View {
        Button {
            perform(action)
        } label: {
            Label {
                Text(action.localizedTitle)
            } icon: {
                Image(systemName: action.systemImage)
            }
        }
    }
}

/// "Update Trail…" of the newer-Trail gate. With the updater on it runs Sparkle's check; without it
/// (Debug) it opens the releases page. A Homebrew install copies its `brew upgrade` command instead
/// (the page would send it past its package manager).
struct NewerTrailUpdateButton: View {
    let info: NewerTrailInfo

    var body: some View {
        Button {
            Self.update(info)
        } label: {
            if info.isHomebrew {
                Label("runtime.action.copy_update_command", systemImage: "doc.on.doc")
            } else {
                Label("runtime.action.update_trail", systemImage: "arrow.down.circle")
            }
        }
    }

    @MainActor
    static func update(_ info: NewerTrailInfo) {
        if info.isHomebrew {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(info.remedy, forType: .string)
        } else if AppUpdater.shared.isEnabled, AppUpdater.shared.canCheckForUpdates {
            AppUpdater.shared.checkForUpdates()
        } else {
            NSWorkspace.shared.open(TrailInstallationChannel.releasesURL)
        }
    }
}
