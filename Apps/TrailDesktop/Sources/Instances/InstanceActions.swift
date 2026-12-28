import AppKit
import SwiftUI
import TrailAppUI
import TrailClient
import TrailLogging
import TrailMirror

struct InstanceControlStatus: View {
    let state: DesktopAppState
    let item: InstanceCard
    let workspace: DeviceWorkspaceController?

    var body: some View {
        HStack(spacing: 4) {
            Text(item.platform.localizedTitle).fixedSize()
            if let agent = workspace?.presence.controllingAgent {
                let brand = DriverAppearance.brand(for: agent.client)
                Text(verbatim: "·")
                DeviceSymbol.image(brand.symbolName)
                    .foregroundStyle(Color(nsColor: brand.color))
                Text(verbatim: agent.client.displayName)
            } else if workspace?.presence.runningScenario != nil {
                Text(verbatim: "·")
                Text("instance.running_scenario")
            }
            if let id = item.deviceID, state.captures.isRecording(deviceID: id) {
                Image(symbol: "trail.record").foregroundStyle(.red)
                    .accessibilityLabel(Text("captures.recording"))
            }
        }
        .lineLimit(1)
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct InstanceTakeOver: View {
    let workspace: DeviceWorkspaceController
    let agent: DeviceDriver
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var highlighted = false

    var body: some View {
        let presence = workspace.presence
        Button { presence.takeOver() } label: {
            Image(symbol: "trail.take-over")
                .frame(width: 26, height: 26)
                .contentShape(.circle)
        }
        .buttonStyle(ControlPillButtonStyle(side: 26))
        .disabled(presence.isTakingOver)
        .foregroundStyle(.primary)
        .background(.tint.opacity(highlighted ? 0.23 : 0), in: .capsule)
        .modifier(ControlPillShake(progress: reduce ? 0 : CGFloat(presence.nudgeCount)))
        .animation(reduce ? nil : .easeOut(duration: 0.36), value: presence.nudgeCount)
        .help(Text("instance.take_over \(agent.client.displayName)"))
        .accessibilityLabel(Text("instance.take_over \(agent.client.displayName)"))
        .task(id: presence.nudgeCount) {
            guard presence.nudgeCount > 0 else { return }
            withAnimation(InstanceMotion.short) { highlighted = true }
            do {
                try await Task.sleep(for: .milliseconds(480))
            } catch {
                DesktopLog.runtime.debug("Instance control hint interrupted code=\(error: error)")
            }
            withAnimation(InstanceMotion.short) { highlighted = false }
        }
    }
}

struct InstanceContextMenu: View {
    let state: DesktopAppState
    let item: InstanceCard
    @Environment(InspectorNavigation.self) private var navigation

    var body: some View {
        InstanceMenu(state: state, item: item, navigation: navigation, context: true)
    }
}

extension DeviceWorkspaceController {
    var instanceInBackground: Bool {
        device.appInstance?.operations.contains("launch_app.activate") == true
            && applications.selectedPresence == .background
    }

    var canReopenInstance: Bool {
        guard let target = device.appInstance else { return false }
        return target.operations.contains("launch_app.relaunch") && target.state == .ready
            && isReady && !presence.isLocked && !applications.isBusy
            && applications.selectedApplicationID == target.applicationID
    }

    func reopenInstance() {
        guard canReopenInstance else { return }
        applications.launch(relaunch: true)
    }

    func resumeInstance() {
        guard instanceInBackground, isReady, !presence.isLocked, !applications.isBusy else { return }
        applications.bringSelectedApplicationForward()
    }
}

private struct InstanceAppActions: View {
    let board: InstanceBoard
    let workspace: DeviceWorkspaceController

    var body: some View {
        if let target = workspace.device.appInstance, !workspace.presence.isLocked {
            if workspace.instanceInBackground {
                Button("app_pill.open", action: workspace.resumeInstance)
                    .disabled(workspace.applications.isBusy)
            } else if workspace.acceptsInput {
                if target.operations.contains("go_home") && target.operations.contains("launch_app.activate") {
                    Button("input.home", symbol: "trail.home", action: workspace.home)
                }
                if target.operations.contains("go_back") {
                    Button("input.back", systemImage: "chevron.backward", action: workspace.back)
                }
                if !workspace.supportedPoses.isEmpty {
                    Menu {
                        ForEach(workspace.supportedPoses, id: \.self) { pose in
                            Toggle(isOn: Binding(
                                get: { workspace.restsInShape(of: pose) },
                                set: { _ in workspace.setPose(pose) }
                            )) {
                                Label { Text(pose.title) } icon: {
                                    Image(symbol: pose.systemImage(on: workspace.canvasDevice.platform))
                                }
                            }
                        }
                    } label: {
                        Label { Text("instance.fold.position") } icon: { Image(symbol: "trail.fold-book") }
                    }
                }
                DeviceButtonsMenu(workspace: workspace)
            }
            if target.operations.contains("launch_app.relaunch") {
                let action = ApplicationPillAction.relaunch
                Button {
                    board.pendingRelaunch = target.deviceID
                } label: {
                    Label { Text(action.menuTitle) } icon: { Image(symbol: action.systemImage) }
                }
                .disabled(!workspace.canReopenInstance)
            }
            Divider()
        }
    }
}

struct InstanceMenu: View {
    let state: DesktopAppState
    let item: InstanceCard
    let navigation: InspectorNavigation
    var context = false

    var body: some View {
        if item.isOpening {
            Button("action.cancel") { state.cancelOpening(item) }
        } else if item.error != nil {
            if let file = item.file {
                Button("action.retry") { state.retryOpening(item, file: file) }
            }
            Button("error.details") { state.presentedError = item.error }
            Button("action.dismiss") { state.dismissFailedInstance(item) }
        } else if let id = item.deviceID {
            let workspace = state.liveWorkspace(for: id)
            let gridActions = context || state.instanceBoard.focused == nil
            if let workspace, workspace.presence.isControlledByAgent {
                Button("control.take_over", symbol: "trail.take-over") { workspace.presence.takeOver() }
                Divider()
            }
            if state.builds.file(for: item) != nil {
                Button("instance.copy", systemImage: "plus.square.on.square") { state.openAppCopies([item]) }
            }
            Button("instance.information", symbol: "trail.info") {
                state.selectInstance(item)
                navigation.switchDevice(to: id) { $0 == .info }
                navigation.select(.info)
                state.isInspectorShown = true
            }
            Button("instance.copy_id", systemImage: "number") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(id, forType: .string)
            }
            if let workspace, item.canExpand {
                Divider()
                InstanceAppActions(board: state.instanceBoard, workspace: workspace)
                if gridActions && !workspace.presence.isLocked {
                    if workspace.canRotate {
                        Button("input.rotate_right", symbol: "trail.rotate-portrait") { workspace.rotateDevice(clockwise: true) }
                            .disabled(!workspace.acceptsInput)
                    }
                    if workspace.device.supportsScreenshot && workspace.acceptsInput {
                        Button("input.screenshot", symbol: "trail.screenshot") {
                            workspace.captureScreenshot(askingWhere: NSEvent.modifierFlags.contains(.option))
                        }
                    }
                }
                SoundMuteMenuItem(sound: workspace.soundOutput)
                if workspace.device.appInstance?.operations.contains("shake") == true,
                   workspace.acceptsInput, !workspace.presence.isLocked {
                    Button("input.shake", symbol: "trail.shake", action: workspace.shake)
                }
                let recording = state.captures.isRecording(deviceID: id)
                if (gridActions || workspace.presence.isLocked) && (recording ||
                    (workspace.device.supportsVideoCapture && state.captures.isAvailable
                        && workspace.acceptsInput && !workspace.presence.isLocked)) {
                    Button {
                        Task {
                            if let error = await state.captures.toggleRecording(deviceID: id) {
                                state.presentedError = error
                            }
                        }
                    } label: {
                        if recording {
                            Label("command.stop_recording", symbol: "trail.stop")
                        } else {
                            Label("command.record_screen", symbol: "trail.record")
                        }
                    }
                }
            }
            if state.canDiscardInstance(id) {
                Divider()
                Button("instance.discard.action", systemImage: "trash", role: .destructive) { state.requestDeleteDevice(id) }
            }
        }
    }
}

struct InstanceSelectionTools: View {
    let state: DesktopAppState
    let board: InstanceBoard

    var body: some View {
        let selection = board.selected
        let copies = selection.compactMap(state.builds.file)
        let free = selection.filter { $0.deviceID.map(state.canDiscardInstance) == true }
        ControlPill {
            Text("instance.selected \(selection.count)").padding(.horizontal, 8)
            if copies.count == selection.count, !copies.isEmpty {
                Button("instance.copies", systemImage: "plus.square.on.square") { state.openAppCopies(selection) }
                    .help(Text("instance.copies"))
            }
            if !free.isEmpty {
                Button("instance.discard_selection", systemImage: "trash", role: .destructive) {
                    state.askToDiscard(free)
                }
                .help(Text(free.count == selection.count ? LocalizedStringResource("instance.discard_selection") : "instance.grid.discard_free"))
            }
            Button("instance.clear_selection", systemImage: "xmark") {
                board.deselect()
                state.syncInstanceSelection()
            }
            .help(Text("instance.clear_selection"))
        }
        .labelStyle(.iconOnly)
    }
}
