import SwiftUI
import TrailMirror

/// The inspector column's content. Group and tool are picked outside it (toolbar group, tab strip
/// accessory), so this only routes and drives each tool's lifecycle.
struct WorkspaceInspectorView: View {
    let state: DesktopAppState
    let navigation: InspectorNavigation

    private var workspace: DeviceWorkspaceController? { state.inspectorWorkspace }
    private var selection: InspectorTool { navigation.tool }

    var body: some View {
        // A device in its own window is not inspected (this round): its tools stay off.
        let ready = workspace.flatMap { $0.isReady && !state.isDetached($0.device.id) ? $0 : nil }
        Group {
            if let ready, mountsSelection(for: ready) {
                readyContent(for: ready)
            } else if ready != nil {
                // The tool was picked for another device, or this device has no channel for it: wait
                // for the strip to move to one it offers instead of calling the daemon for it.
                unavailableContent
            } else if let workspace, selection == .info, !state.isDetached(workspace.device.id) {
                // The device's own facts need no Session: Info shows for a device that is off,
                // disconnected or still opening. The other tools keep waiting for the Session.
                infoContent(for: workspace, showsVolatile: false)
            } else {
                unavailableContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The column stays mounted with the inspector closed and while its device is in its own window: the
        // reader's tool is open only when it is seen.
        .task(id: ScreenReaderTarget(
            workspaceID: workspace.map { ObjectIdentifier($0) },
            isSeen: ready.map { seesScreenReader(of: $0) } ?? false,
            inspectionEpoch: workspace?.inspectionEpoch
        )) {
            guard let workspace else { return }
            if let ready, seesScreenReader(of: ready) {
                await ready.screenReader.activate()
            } else {
                await workspace.screenReader.deactivate()
            }
        }
        // Captures replaces the column.
        .onDisappear {
            guard let reader = workspace?.screenReader else { return }
            Task { await reader.deactivate() }
        }
        .forgetDeviceConfirmation(state: state, origin: .inspector)
        .stopUsingConfirmation(state: state, origin: .inspector)
        // The crash pill's "View" over the device opens the crash here.
        .onChange(of: workspace?.crashes.revealRequest) {
            guard let workspace, let crashID = workspace.crashes.consumeReveal() else { return }
            navigation.select(.crashes)
            workspace.crashes.openCrash(crashID)
        }
    }

    /// A tool mounts only for the device it was resolved for, and only when the device offers it.
    private func mountsSelection(for workspace: DeviceWorkspaceController) -> Bool {
        navigation.deviceID == workspace.device.id && selection.isOffered(by: workspace)
    }

    private func seesScreenReader(of workspace: DeviceWorkspaceController) -> Bool {
        selection == .screenReader && state.isInspectorShown && mountsSelection(for: workspace)
    }

    private func readyContent(for workspace: DeviceWorkspaceController) -> some View {
        let logsTarget = logsTarget(for: workspace)
        return toolContent(for: workspace)
            // A device unlocked by its user: the tools that waited for the unlock load again.
            .id(workspace.inspectionEpoch)
            // Info's status line and Network's source both read it (HTTP only).
            .task(id: ReactNativeTarget(
                workspaceID: ObjectIdentifier(workspace),
                applicationID: workspace.applications.selectedApplicationID
            )) {
                guard !workspace.device.isInstance || workspace.network.canInspectAppMetro else { return }
                await workspace.reactNative.observe(applicationID: workspace.applications.selectedApplicationID)
            }
            .task(id: logsTarget) {
                await workspace.logs.setTarget(applicationID: logsTarget.applicationID)
            }
            .task(id: AccessibilityTarget(
                workspaceID: ObjectIdentifier(workspace),
                active: selection.usesAccessibility
            )) {
                if !selection.usesAccessibility {
                    await workspace.accessibility.stop()
                }
            }
            // Enrollment only: prompt detection is held by the notice over the mirror
            // (`DeviceSurfaceNotice`) whenever an app is selected, whatever tab is open.
            .task(id: BiometricsTarget(
                workspaceID: ObjectIdentifier(workspace),
                active: selection == .permissions && !workspace.toolAvailability.isUnsupported("biometrics")
            )) {
                if selection == .permissions, !workspace.toolAvailability.isUnsupported("biometrics") {
                    await workspace.biometrics.hold(.enrollmentUI)
                }
            }
            .task(id: ToolTarget(
                workspaceID: ObjectIdentifier(workspace),
                selection: selection,
                applicationID: workspace.applications.selectedApplicationID,
                inspectionEpoch: workspace.inspectionEpoch
            )) {
                await synchronizeToolLifecycle(for: workspace)
                if selection == .performance {
                    await workspace.performance.activate(
                        applicationID: workspace.applications.selectedApplicationID
                    )
                } else {
                    await workspace.performance.deactivate()
                }
            }
    }

    @ViewBuilder
    private var unavailableContent: some View {
        if state.showsInstances, workspace == nil {
            ContentUnavailableView {
                Label("instance.inspector.select", symbol: "trail.device-grid")
            }
        } else if let workspace, state.isDetached(workspace.device.id) {
            let deviceID = workspace.device.id
            ContentUnavailableView {
                Label("inspector.detached", symbol: "trail.detached-window")
            } description: {
                Text("inspector.detached_description")
            } actions: {
                Button("window.attach_here") { state.attachDevice(deviceID) }
            }
        } else if let workspace, workspace.state == .notInUse {
            ContentUnavailableView {
                Label("inspector.device_use", symbol: "trail.usb")
            }
        } else if let workspace, workspace.device.state == .stopped {
            ContentUnavailableView {
                Label("inspector.device_inactive", symbol: "trail.power")
            }
        } else if let workspace, case let .inputUnavailable(error) = workspace.state {
            ContentUnavailableView {
                Label("workspace.input_unavailable", symbol: "trail.stop-using")
            } description: {
                Text(error.localizationKey)
            } actions: {
                Button("action.retry", action: workspace.retry)
            }
        } else if let workspace, let guidance = DesktopPhysicalDeviceGuidance(device: workspace.device) {
            // A physical device Trail cannot reach (unplugged, not trusted, Developer Mode off): nothing is
            // being prepared, so the inspector says what the card over the mirror says.
            ContentUnavailableView {
                Label(guidance.title, symbol: guidance.systemImage)
            } description: {
                Text(guidance.detail)
            }
        } else if workspace != nil {
            ContentUnavailableView {
                Label("inspector.preparing", systemImage: "hourglass")
            } actions: {
                ProgressView()
                    .controlSize(.small)
            }
        } else {
            ContentUnavailableView("inspector.no_device", systemImage: "sidebar.trailing")
        }
    }

    private func infoContent(for workspace: DeviceWorkspaceController, showsVolatile: Bool) -> some View {
        let device = workspace.device
        return InfoInspectorView(
            device: device,
            selectedApplicationID: workspace.applications.selectedApplicationID,
            selectedApplicationName: workspace.applications.selectedApplication?.name,
            instanceName: state.instanceBoard.card(deviceID: device.id).map(state.builds.title),
            instanceVersion: state.builds.versions[device.id],
            instanceIcon: state.instanceBoard.card(deviceID: device.id).flatMap(state.builds.icon),
            instanceInspector: workspace.network.canInspectAppMetro ? workspace.reactNative : nil,
            services: workspace.services,
            regional: workspace.regional,
            toolAvailability: workspace.toolAvailability,
            rotationLock: workspace.rotationLock,
            sound: workspace.soundOutput,
            installSoundDriver: { state.offerSoundDriver() },
            pairing: state.pairing,
            showsVolatile: showsVolatile,
            forget: device.canForget ? { state.requestForgetDevice(device.id, from: .inspector) } : nil,
            stopUsing: device.isPhysical && device.canStopUsing
                ? { state.requestStopUsing(device.id, from: .inspector) } : nil,
            keepRegionalCurrent: { [workspace] in await workspace.keepRegionalCurrent() },
            relaunchArguments: { [applications = workspace.applications] in
                applications.selectedApplicationID.map(applications.launchArguments(for:)) ?? []
            }
        )
    }

    @ViewBuilder
    private func toolContent(for workspace: DeviceWorkspaceController) -> some View {
        switch selection {
        case .applications:
            ApplicationsInspectorView(
                controller: workspace.applications,
                reactNative: workspace.reactNative,
                platform: workspace.device.platform,
                showCrash: { crashID in
                    navigation.select(.crashes)
                    workspace.crashes.openCrash(crashID)
                }
            )
        case .info:
            // The Session sections need the device open: a physical one only while in use.
            infoContent(for: workspace, showsVolatile: workspace.device.allowsWorkspaceSession)
        case .logs:
            LogsInspectorView(
                controller: workspace.logs,
                applicationID: workspace.applications.selectedApplicationID,
                isPhysicalIPhone: workspace.device.isPhysical && workspace.device.platform == .iOS
            )
        case .crashes:
            CrashesInspectorView(
                controller: workspace.crashes,
                applications: workspace.applications,
                showApplications: { navigation.select(.applications) }
            )
        case .accessibilitySettings, .accessibilityElements:
            AccessibilityInspectorView(
                controller: workspace.accessibility,
                lens: selection == .accessibilitySettings ? .settings : .elements
            )
        case .screenReader:
            ScreenReaderInspectorView(
                controller: workspace.screenReader,
                platform: workspace.device.platform,
                showInElements: { point in
                    navigation.select(.accessibilityElements)
                    workspace.accessibility.elements.select(at: point)
                }
            )
        case .permissions:
            PermissionsInspectorView(
                controller: workspace.permissions,
                biometricsController: workspace.biometrics,
                showsBiometrics: !workspace.toolAvailability.isUnsupported("biometrics"),
                showsPermissions: !workspace.toolAvailability.isUnsupported("permissions"),
                showsReset: !workspace.device.isInstance || workspace.toolAvailability.isReady("permissions", operation: "reset") == true,
                applicationID: workspace.applications.selectedApplicationID,
                platform: workspace.device.platform,
                showApplications: { navigation.select(.applications) }
            )
        case .appData:
            AppDataInspectorView(
                controller: workspace.appData,
                applicationID: workspace.applications.selectedApplicationID,
                showApplications: { navigation.select(.applications) }
            )
        case .performance:
            PerformanceInspectorView(
                controller: workspace.performance,
                applicationID: workspace.applications.selectedApplicationID,
                isPhysicalIPhone: workspace.device.isPhysical && workspace.device.platform == .iOS
            )
        case .deepLinks:
            DeepLinksInspectorView(
                controller: workspace.deepLinks,
                deviceID: workspace.device.id,
                applicationID: workspace.applications.selectedApplicationID,
                showApplications: { navigation.select(.applications) }
            )
        case .push:
            PushInspectorView(
                applications: workspace.applications,
                isAndroid: workspace.device.platform == .android,
                isPhysical: workspace.device.isPhysical,
                showApplications: { navigation.select(.applications) }
            )
            .id(workspace.device.id)
        case .location:
            LocationTab(
                controller: workspace.location,
                isPhysicalIPhone: workspace.device.isPhysical && workspace.device.platform == .iOS,
                deviceDiagnosticCode: workspace.device.diagnosticCode
            )
        case .network:
            NetworkInspectorView(
                controller: workspace.network,
                applicationID: workspace.applications.selectedApplicationID,
                reactNative: workspace.reactNative,
                showApplications: { navigation.select(.applications) }
            )
        case .camera:
            CameraInspectorView(
                controller: workspace.camera,
                hostCameraController: workspace.hostCamera,
                applicationID: workspace.applications.selectedApplicationID,
                applicationName: workspace.applications.selectedApplication?.name,
                platform: workspace.device.platform,
                applicationLifecycleFeedback: workspace.applications.lifecycleFeedback,
                isApplicationBusy: workspace.applications.isBusy,
                showApplications: { navigation.select(.applications) },
                confirmColdBoot: workspace.confirmCameraColdBoot,
                reopenApplication: { workspace.applications.launch(relaunch: true) }
            )
        case .microphone:
            MicrophoneInspectorView(
                controller: workspace.microphone,
                applicationID: workspace.applications.selectedApplicationID,
                showApplications: { navigation.select(.applications) }
            )
        }
    }

    private func logsTarget(for workspace: DeviceWorkspaceController) -> LogsTarget {
        LogsTarget(
            workspaceID: ObjectIdentifier(workspace),
            applicationID: selection == .logs
                ? workspace.applications.selectedApplicationID
                : nil
        )
    }

    private func synchronizeToolLifecycle(for workspace: DeviceWorkspaceController) async {
        workspace.permissions.setTarget(
            applicationID: selection == .permissions && !workspace.toolAvailability.isUnsupported("permissions")
                ? workspace.applications.selectedApplicationID
                : nil
        )
        workspace.appData.setTarget(
            applicationID: selection == .appData
                ? workspace.applications.selectedApplicationID
                : nil
        )
        if selection == .deepLinks {
            workspace.deepLinks.setTarget(
                deviceID: workspace.device.id,
                applicationID: workspace.applications.selectedApplicationID
            )
        } else {
            await workspace.deepLinks.stop()
        }
        if selection == .location {
            await workspace.location.activate()
        } else {
            await workspace.location.deactivate()
        }
        if selection == .network {
            await workspace.network.activate(
                applicationID: workspace.applications.selectedApplicationID
            )
        } else {
            await workspace.network.deactivate()
        }
        if selection == .camera {
            await workspace.camera.activate(
                applicationID: workspace.applications.selectedApplicationID
            )
            workspace.hostCamera.activate()
        } else {
            await workspace.camera.deactivate()
            await workspace.hostCamera.tearDown()
        }
    }

    private struct ReactNativeTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let applicationID: String?
    }

    private struct LogsTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let applicationID: String?
    }

    private struct AccessibilityTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let active: Bool
    }

    private struct BiometricsTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let active: Bool
    }

    private struct ScreenReaderTarget: Hashable {
        let workspaceID: ObjectIdentifier?
        let isSeen: Bool
        let inspectionEpoch: UInt64?
    }

    private struct ToolTarget: Hashable {
        let workspaceID: ObjectIdentifier
        let selection: InspectorTool
        let applicationID: String?
        let inspectionEpoch: UInt64
    }
}
