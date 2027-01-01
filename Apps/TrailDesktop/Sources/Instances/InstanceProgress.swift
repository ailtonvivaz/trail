import SwiftUI
import TrailAppUI
import TrailLogging
import TrailMirror

extension DesktopAppState {
    func dismissFailedInstance(_ item: InstanceCard) {
        guard item.error != nil else { return }
        let wasSelected = instanceBoard.selection.contains(item.id)
        instanceBoard.dismiss(item)
        if wasSelected { syncInstanceSelection() }
        if instanceOpenError == item.error { instanceOpenError = nil }
    }

    func retryOpening(_ item: InstanceCard, file: URL) {
        guard item.error != nil else { return }
        dismissFailedInstance(item)
        openAppBuild([file], loopbackPort: item.requestedPort, deviceSound: item.requestedSound, metro: item.requestedMetro, foldable: item.requestedFoldable, offline: item.requestedOffline)
    }
}

/// The first picture and input readiness are independent. Waiting for a frame never
/// resubmits the launch, and dismissing a failed launch cannot remove a live target.
struct InstanceProgress: View {
    let state: DesktopAppState
    let item: InstanceCard
    let owner: DeviceWorkspaceController?
    @State private var slow = false
    @State private var inView = true

    private var discarding: Bool {
        item.isDiscarding || item.deviceID.map(state.deletingDeviceIDs.contains) == true
    }

    var body: some View {
        VStack(spacing: 10) {
            if discarding {
                progress(item.cancelling ? "instance.cancelling" : "instance.discarding")
            } else if let error = item.error {
                failure(error)
                HStack {
                    Button("action.dismiss") { state.dismissFailedInstance(item) }
                    if let file = item.file {
                        Button("action.retry") { state.retryOpening(item, file: file) }
                    }
                }
            } else if item.instance?.state == .cleanupRequired, let id = item.deviceID {
                Image(symbol: "trail.warning").font(.title2)
                Text("error.instance_cleanup").foregroundStyle(.secondary)
                Button("instance.discard.action", role: .destructive) { state.requestDeleteDevice(id) }
            } else if item.isOpening {
                progress(slow ? "instance.slow" : "instance.opening")
                Button("action.cancel") { state.cancelOpening(item) }
            } else if let owner, case let .failed(error) = owner.state {
                failure(error)
                if error.retryable { Button("action.retry") { owner.retry() } }
            } else if let owner, case let .failed(error) = owner.stream.state {
                failure(PresentationError.map(error))
                Button("action.retry") { owner.stream.retry() }
            } else if let owner, case let .inputUnavailable(error) = owner.state, !owner.stream.hasPresentedFrame {
                failure(error)
                Button("action.retry") { owner.retry() }
            } else {
                progress(slow ? "instance.screen.slow" : "instance.screen.wait")
                if slow, let owner {
                    Button("action.retry") { owner.stream.retry() }
                }
            }
        }
        .padding(6)
        .multilineTextAlignment(.center)
        .controlSize(.small)
        .animation(InstanceMotion.short, value: slow)
        .animation(InstanceMotion.short, value: item.deviceID)
        .onScrolledIntoView { inView = $0 }
        .task(id: state.instanceBoard.wait(for: item, inView: inView)) {
            slow = false
            guard state.instanceBoard.wait(for: item, inView: inView) != nil else { return }
            do {
                try await Task.sleep(for: .seconds(8))
                slow = true
            } catch {
                DesktopLog.runtime.debug("Instance wait hint cancelled code=\(error: error)")
            }
        }
    }

    private func progress(_ message: LocalizedStringResource) -> some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(.secondary)
        }
    }

    private func failure(_ error: PresentationError) -> some View {
        VStack(spacing: 8) {
            Image(symbol: "trail.error").font(.title2)
            Text(error.localizationKey)
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .help(Text(error.localizationKey))
            Button("error.details") { state.presentedError = error }
                .buttonStyle(.link)
        }
    }
}
