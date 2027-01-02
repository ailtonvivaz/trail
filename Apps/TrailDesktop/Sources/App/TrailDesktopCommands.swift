import SwiftUI
import TrailClient
import UniformTypeIdentifiers

struct TrailDesktopCommands: Commands {
    let state: DesktopAppState
    let showCaptures: () -> Void
    let showWelcome: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // The menu bar's commands exist from launch, the main window's views may not (a launch that
        // keeps its window closed, the onboarding's or a capture's, never builds them): the bridge
        // gets the scene's `openWindow` from here too, so the main window can always be opened.
        let _ = MainWindowBridge.shared.install(openWindow: { [openWindow] in openWindow(id: MainWindowScene.id) })
        CommandGroup(replacing: .appInfo) {
            Button("about.title") {
                openWindow(id: AboutWindowScene.about)
            }
            // Inside the group that replaces About: a separate `after: .appInfo` group is dropped
            // by this replacement, whichever order they are declared in.
            if AppUpdater.shared.isEnabled {
                Button("command.check_for_updates") {
                    AppUpdater.shared.checkForUpdates()
                }
                .disabled(!AppUpdater.shared.canCheckForUpdates)
            }
        }

        CommandGroup(after: .newItem) {
            if state.supportsInstances {
                Button("instance.new.action") {
                    MainWindowBridge.shared.show()
                    state.instanceBoard.presentingCreator = true
                }
                .keyboardShortcut("n", modifiers: .command)
            }
            Button("command.open_scenario") { Self.openScenario(in: state) }
                .keyboardShortcut("o", modifiers: .command)
        }

        CommandGroup(after: .help) {
            Button("command.welcome") { showWelcome() }
            Button("command.export_diagnostics") {
                state.diagnostics.export()
            }
            .disabled(!state.diagnostics.isAvailable)
        }

        #if DEBUG
        CommandMenu("Debug") {
            Button {
                RemotePairingNotifier.shared.notifyPaired(deviceName: "iPhone de Ada", clientID: "debug-fake-client")
            } label: {
                Text(verbatim: "Simulate Paired Notice")
            }
        }
        #endif

        CommandGroup(before: .windowList) {
            Button("captures.title") {
                showCaptures()
            }
            .keyboardShortcut("2", modifiers: [.command, .shift])
            Divider()
        }

        CommandGroup(after: .sidebar) {
            // The shown context's inspector: the device's tools, or the Captures' preview and facts.
            Button("toolbar.inspector_help") {
                if state.showsGallery { state.isCapturesInspectorShown.toggle() } else { state.isInspectorShown.toggle() }
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
        }

        CommandMenu("command.device_menu") {
            if TrailClientFeatures.androidWirelessPairing {
                Button("pairing.menu") {
                    MainWindowBridge.shared.show()
                    Task { await state.pairing.presentPairing() }
                }

                Divider()
            }

            Button("command.previous_device") {
                state.selectPreviousDevice()
            }
            .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            .disabled(state.catalogDevices.isEmpty)

            Button("command.next_device") {
                state.selectNextDevice()
            }
            .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            .disabled(state.catalogDevices.isEmpty)

            Divider()

            if state.commandWorkspace?.device.supportsScreenshot != false {
                Button("command.screenshot") {
                    Self.captureScreenshot(in: state)
                }
                .keyboardShortcut("s", modifiers: .command)
                .disabled(state.commandWorkspace?.canTakeScreenshot != true)

                Button("command.screenshot_save_as") {
                    state.commandWorkspace?.captureScreenshot(askingWhere: true)
                }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(state.commandWorkspace?.canTakeScreenshot != true)
            }
            if state.commandWorkspace?.device.isInstance != true {
                Button("input.full_page") {
                    state.commandWorkspace?.captureScreenshot(fullPage: true)
                }
                .disabled(state.commandWorkspace?.canTakeScreenshot != true)
            }
            if state.commandWorkspace?.device.supportsVideoCapture != false || Self.isRecording(state) {
                Button(Self.isRecording(state) ? LocalizedStringResource("command.stop_recording") : "command.record_screen") {
                    guard let deviceID = state.commandWorkspace?.device.id else { return }
                    Task {
                        if let error = await state.captures.toggleRecording(deviceID: deviceID) {
                            state.commandWorkspace?.presentedError = error
                        }
                    }
                }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!state.captures.isAvailable || (state.commandWorkspace?.acceptsInput != true && !Self.isRecording(state)))
            }

            Divider()

            let workspace = state.commandWorkspace
            if !state.showsInstances || workspace != nil {
                let operations = workspace?.device.appInstance?.operations
                if workspace?.instanceInBackground == true {
                    Button("app_pill.open") { state.commandWorkspace?.resumeInstance() }
                        .disabled(workspace?.applications.isBusy == true || workspace?.presence.isLocked == true)
                } else {
                    if operations?.contains("go_home") != false && operations?.contains("launch_app.activate") != false {
                        Button("command.home") { state.commandWorkspace?.home() }
                            .keyboardShortcut("h", modifiers: [.command, .shift])
                            .disabled(workspace?.acceptsInput != true || workspace?.presence.isLocked == true)
                    }
                    if operations?.contains("go_back") != false {
                        Button("command.back") { state.commandWorkspace?.back() }
                            .keyboardShortcut("[", modifiers: .command)
                            .disabled(workspace?.acceptsInput != true || workspace?.presence.isLocked == true)
                    }
                    DeviceButtonsMenu(workspace: workspace)
                }
                if operations?.contains("get_screen_reader") != false {
                    ScreenReaderMenu(workspace: workspace)
                }
                Divider()
            }

            // One button whose title and shortcut follow the target: an `if`/`else` of two buttons
            // left the detach item enabled with no target (its `disabled` never refreshed).
            let target = state.commandWorkspace?.device.id
            if !state.showsInstances || state.focusedDetachedDeviceID != nil {
                let isDetached = target.map(state.isDetached) ?? false
                Button(isDetached ? "window.attach" : "window.detach") {
                    guard let target else { return }
                    if isDetached { state.attachDevice(target) } else { state.detachDevice(target) }
                }
                .keyboardShortcut(isDetached ? nil : KeyboardShortcut("d", modifiers: [.command, .shift]))
                .disabled(target == nil)

                Divider()

                Button("workspace.show_device") {
                    state.commandWorkspace?.showDevice()
                }
                .disabled(state.commandWorkspace?.canShowDevice != true)

                Divider()

                Button("command.restart_device") {
                    state.commandWorkspace?.requestDeviceRestartConfirmation()
                }
                .disabled(state.commandWorkspace?.canRestartDevice != true)

                Button("command.shutdown_device") {
                    state.commandWorkspace?.requestDeviceStopConfirmation()
                }
                .disabled(state.commandWorkspace?.canStopDevice != true)

                Divider()
            }

            // The sidebar menu's Delete, for the keyboard and AX (A6); the confirmation is the window's.
            let deletable = target.flatMap { id in
                state.devices.first {
                    $0.id == id && $0.canDelete && !state.deletingDeviceIDs.contains(id)
                        && (!$0.isInstance || state.canDiscardInstance(id))
                }
            }
            Button(deletable?.isInstance == true ? LocalizedStringResource("instance.discard.action") : "device.delete.action") {
                guard let deletable else { return }
                MainWindowBridge.shared.show()
                state.requestDeleteDevice(deletable.id)
            }
            .disabled(deletable == nil)
        }
    }

    /// The Open panel for Scenario files.
    @MainActor
    private static func openScenario(in state: DesktopAppState) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "trail") ?? .yaml]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { state.openScenarioFile(url, nil) }
    }

    @MainActor
    static func captureScreenshot(in state: DesktopAppState) {
        state.commandWorkspace?.captureScreenshot()
    }

    @MainActor
    private static func isRecording(_ state: DesktopAppState) -> Bool {
        state.commandWorkspace.map { state.captures.isRecording(deviceID: $0.device.id) } ?? false
    }
}
