import Foundation
import SwiftUI
import TrailMedia
import TrailMirror

/// What a notice of the ladder (`DeviceSurface`) asks of the device. Each app maps it to its own
/// workspace: the Desktop retries the mirror on its stream, the mobile app asks its Mac.
public enum DeviceSurfaceAction: Sendable, Equatable {
    case start
    /// Opens the workspace again after it failed or its input did not come up.
    case retry
    case takeOver
    /// Uses a physical device, also as the retry of a failed use.
    case use
    case stopUsing
    /// Takes the iPhone's screen back from the app that took it.
    case showScreen
    case retryMirror
    /// Boots again through Trail an Emulator opened outside it, the only way its mirror comes back.
    case reopenThroughTrail
    /// Prompts macOS for Camera permission before starting CoreMediaIO mirroring on iOS 26.
    case requestCameraAccess
    /// Opens macOS System Settings › Privacy & Security › Camera after permission was denied.
    case openCameraSettings
}

/// What the words of a notice need beyond the ladder itself, as values each app fills from what it
/// knows. Everything is optional: what a client does not know yet reads as the plain wording.
public struct DeviceSurfaceContext {
    public enum PowerAction: Sendable, Equatable {
        case start
        case stop
        case restart
    }

    /// The power action whose failure the workspace reports, so the title names it.
    public var failedPowerAction: PowerAction?
    /// Why the workspace failed or its input is unavailable.
    public var failureDetail: LocalizedStringResource?
    /// Why the mirror was lost.
    public var mirrorFailureDetail: LocalizedStringResource?
    /// What a physical device Trail cannot reach asks of its user: the same guidance the ladder got.
    public var physicalGuidance: PhysicalDeviceGuidance?
    /// The worktree of the development build that holds the device, which tells lanes apart better
    /// than their data folders.
    public var holderWorktree: String?
    /// This client's home folder, shortened to `~` in the holder's data folder. Nil when the
    /// holder runs on another machine (the mobile app's Mac), whose home is not this one.
    public var homeDirectory: String?
    /// The route a physical device's mirror comes back over; nil for any other device, or while
    /// no route is active.
    public var reconnectRoute: DeviceSurfaceRoute?

    public init(
        failedPowerAction: PowerAction? = nil,
        failureDetail: LocalizedStringResource? = nil,
        mirrorFailureDetail: LocalizedStringResource? = nil,
        physicalGuidance: PhysicalDeviceGuidance? = nil,
        holderWorktree: String? = nil,
        homeDirectory: String? = nil,
        reconnectRoute: DeviceSurfaceRoute? = nil
    ) {
        self.failedPowerAction = failedPowerAction
        self.failureDetail = failureDetail
        self.mirrorFailureDetail = mirrorFailureDetail
        self.physicalGuidance = physicalGuidance
        self.holderWorktree = holderWorktree
        self.homeDirectory = homeDirectory
        self.reconnectRoute = reconnectRoute
    }
}

/// The words of every rung of the ladder, the same in both apps. The keys live in each app's
/// catalog with the same values (canvas plan §5.1).
@MainActor
public enum DeviceSurfaceWording {
    public static func text(for surface: DeviceSurface, context: DeviceSurfaceContext) -> DeviceSurfaceText {
        switch surface {
        case .preparing: return DeviceSurfaceText(title: "surface.preparing")
        case .hostUnreachable: return DeviceSurfaceText(title: "mac.unreachable")
        case .unavailable: return DeviceSurfaceText(title: "device.state.unavailable")
        case .off: return DeviceSurfaceText(title: "workspace.device_off")
        case .starting: return DeviceSurfaceText(title: "surface.starting")
        case .stopping: return DeviceSurfaceText(title: "surface.stopping")
        case .restarting: return DeviceSurfaceText(title: "surface.restarting")
        case .deleting: return DeviceSurfaceText(title: "surface.deleting")
        case .workspaceFailed:
            return DeviceSurfaceText(title: failureTitle(context.failedPowerAction), detail: context.failureDetail)
        case .physicalUnavailable:
            // The ladder got its guidance from this same device, so it is there; the generic
            // failure only covers a client that resolved it from somewhere else.
            guard let guidance = context.physicalGuidance else {
                return DeviceSurfaceText(title: "surface.workspace_failed")
            }
            return DeviceSurfaceText(title: guidance.title, detail: guidance.detail)
        case let .heldByOtherTrail(holder):
            // A development build names its worktree (which checkout holds the device); otherwise
            // the data folder. Neither named: no line rather than an empty one.
            let worktree = context.holderWorktree
            let folder = DeviceSurfaceHolder.folderName(holder.dataHome, home: context.homeDirectory)
            return DeviceSurfaceText(
                title: "surface.held_by_other_trail",
                location: worktree ?? (holder.dataHome.isEmpty ? nil : folder),
                locationAccessibilityLabel: worktree.map { LocalizedStringResource("surface.held_by_other_trail.worktree \($0)") }
                    ?? "surface.held_by_other_trail.detail \(folder)",
                help: Text(verbatim: holder.dataHome)
            )
        case .takingOver: return DeviceSurfaceText(title: "surface.taking_over")
        case let .connectedFree(route):
            return DeviceSurfaceText(
                title: route == .network ? "surface.use.connected_wifi" : "surface.use.connected_usb"
            )
        case .usageOpening: return DeviceSurfaceText(title: "surface.usage.opening")
        case .usageStopping: return DeviceSurfaceText(title: "surface.usage.stopping")
        case .usageReconnecting:
            return DeviceSurfaceText(title: "surface.usage.reconnecting", detail: "surface.usage.reconnecting.detail")
        case let .usageFailed(code, reason):
            return DeviceSurfaceText(
                title: "surface.usage.failed",
                detail: reason.flatMap(usageFailureDetail) ?? "surface.usage.failed.detail",
                help: Text(verbatim: code ?? "")
            )
        case .connecting: return DeviceSurfaceText(title: "surface.mirror.connecting")
        case let .reconnecting(attempt):
            return DeviceSurfaceText(
                title: reconnectingTitle(context.reconnectRoute),
                help: Text("surface.mirror.attempt \(attempt)")
            )
        case .mirrorLost:
            return DeviceSurfaceText(title: "surface.mirror.lost", detail: context.mirrorFailureDetail)
        case .mirrorTaken:
            return DeviceSurfaceText(title: "surface.mirror.taken", detail: "surface.mirror.taken.detail")
        case let .cameraPermissionRequired(denied):
            let iOSVersion = String(PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion)
            return DeviceSurfaceText(
                title: denied ? "surface.mirror.camera_permission.denied.title" : "surface.mirror.camera_permission.title",
                detail: denied
                    ? "surface.mirror.camera_permission.denied.detail \(iOSVersion)"
                    : "surface.mirror.camera_permission.detail \(iOSVersion)"
            )
        case .preparingInput: return DeviceSurfaceText(title: "workspace.preparing_input")
        case .inputUnavailable:
            return DeviceSurfaceText(title: "workspace.input_unavailable", detail: context.failureDetail)
        }
    }

    /// What to do when the device use failed for a reason trying again alone does not fix.
    static func usageFailureDetail(_ reason: String) -> LocalizedStringResource? {
        TrailErrorWording.runnerReasonKey(reason)
    }

    private static func failureTitle(_ action: DeviceSurfaceContext.PowerAction?) -> LocalizedStringResource {
        switch action {
        case .start: "surface.start_failed"
        case .stop: "surface.stop_failed"
        case .restart: "surface.restart_failed"
        case nil: "surface.workspace_failed"
        }
    }

    /// A physical device names the route the mirror comes back over (the cable is preferred, so
    /// it is USB when the cable is there, else Wi-Fi); any other device reconnects plainly.
    private static func reconnectingTitle(_ route: DeviceSurfaceRoute?) -> LocalizedStringResource {
        switch route {
        case .usb: "device.route.reconnecting_usb"
        case .network: "device.route.reconnecting_wifi"
        case nil: "surface.mirror.reconnecting"
        }
    }
}
