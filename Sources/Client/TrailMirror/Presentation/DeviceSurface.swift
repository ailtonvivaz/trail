import Foundation
import SwiftUI
import TrailLogging

/// What covers the device area when its screen cannot be used or needs an answer: the Mac is
/// unreachable, the device is off or between states, another Trail holds it, the mirror is down.
/// Pure and platform-neutral: the Desktop and the mobile app resolve the same ladder from what
/// each knows (`DeviceSurfaceInput`) and render it with their own text (`DeviceSurfaceNoticeView`).
public enum DeviceSurface: Equatable, Sendable {
    case preparing
    case hostUnreachable
    case off
    case starting
    case stopping
    case restarting
    /// Delete Device is running: the device is going away.
    case deleting
    /// The device's runtime or system image is missing.
    case unavailable
    case workspaceFailed(DeviceSurfaceFailure)
    /// A physical device Trail cannot reach, with the one thing to do about it; the state arrives
    /// by push, so the notice offers no action.
    case physicalUnavailable(DeviceSurfaceGuidance)
    case takingOver
    case heldByOtherTrail(DeviceSurfaceHolder)
    /// A physical device the Mac reaches and Trail does not use: the route and Use.
    case connectedFree(DeviceSurfaceRoute)
    case usageOpening
    case usageStopping
    case usageReconnecting
    /// `reason`: the failure's `reason` detail when it named one (`DeviceUsage.failureReason`).
    case usageFailed(code: String?, reason: String?)
    case connecting
    case reconnecting(attempt: Int)
    case mirrorLost(DeviceSurfaceFailure?)
    /// Another app (Xcode, Device Hub, another mirror) took the iPhone's screen: the mirror waits
    /// for the user instead of taking it back on its own, or both would fight over it.
    case mirrorTaken
    /// USB mirroring up to iOS `PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion` uses CoreMediaIO, which requires macOS Camera permission.
    /// Presenting this notice first lets the user understand why before macOS shows the system prompt.
    case cameraPermissionRequired(denied: Bool)
    case preparingInput
    case inputUnavailable(DeviceSurfaceFailure)

    /// The passing states of opening a device: the workspace waits to start, then input prepares.
    /// They show a bare spinner until `DeviceSurfaceTiming.preparingCardDelay` has passed.
    public var isPreparing: Bool {
        switch self {
        case .preparing, .preparingInput: true
        default: false
        }
    }

    public var showsProgress: Bool {
        switch self {
        case .preparing, .starting, .stopping, .restarting, .deleting, .takingOver, .connecting, .reconnecting,
             .preparingInput, .usageOpening, .usageStopping, .usageReconnecting: true
        case .hostUnreachable, .off, .unavailable, .workspaceFailed, .physicalUnavailable,
             .heldByOtherTrail, .connectedFree, .usageFailed, .mirrorLost, .mirrorTaken,
             .cameraPermissionRequired, .inputUnavailable: false
        }
    }

    public var systemImage: String? {
        switch self {
        case .off: "power"
        case .hostUnreachable: "wifi.exclamationmark"
        case .unavailable, .workspaceFailed, .mirrorLost, .usageFailed: "exclamationmark.triangle.fill"
        case let .physicalUnavailable(guidance): guidance.systemImage
        case .heldByOtherTrail: "person.2.fill"
        case let .connectedFree(route): route == .network ? "wifi" : "cable.connector"
        case .mirrorTaken: "rectangle.on.rectangle"
        case .cameraPermissionRequired: "camera.fill"
        case .inputUnavailable: "hand.raised.slash"
        default: nil
        }
    }

    /// Whether the notice offers an action (Start, Retry, Take Over…).
    public var hasActions: Bool {
        switch self {
        case .off, .heldByOtherTrail, .connectedFree, .usageFailed, .mirrorLost, .mirrorTaken,
             .cameraPermissionRequired, .inputUnavailable: true
        case let .workspaceFailed(failure): failure.retryable
        default: false
        }
    }
}

/// A failure as the ladder needs it: whether Retry can help. The caller keeps the error itself
/// and words it; `token` tells two failures apart for animations.
public struct DeviceSurfaceFailure: Equatable, Hashable, Sendable {
    public var token: String
    public var retryable: Bool
    /// An Emulator opened outside Trail: only Trail booting it again brings the mirror back.
    public var needsTrailBoot: Bool
    /// Another app took the physical device's screen (`media_session_taken`).
    public var mediaSessionTaken: Bool
    /// CoreMediaIO mirroring (iOS up to `PhysicalDeviceMirroring.lastCoreMediaIOMajorVersion`) requires macOS Camera permission (`camera_permission_required`).
    public var cameraPermissionRequired: Bool
    /// macOS Camera permission was denied or restricted (`camera_permission_denied`).
    public var cameraPermissionDenied: Bool

    public init(
        token: String,
        retryable: Bool = true,
        needsTrailBoot: Bool = false,
        mediaSessionTaken: Bool = false,
        cameraPermissionRequired: Bool = false,
        cameraPermissionDenied: Bool = false
    ) {
        self.token = token
        self.retryable = retryable
        self.needsTrailBoot = needsTrailBoot
        self.mediaSessionTaken = mediaSessionTaken
        self.cameraPermissionRequired = cameraPermissionRequired
        self.cameraPermissionDenied = cameraPermissionDenied
    }
}

/// The route a physical device is reached by.
public enum DeviceSurfaceRoute: Equatable, Hashable, Sendable {
    case usb
    case network
}

/// Why a physical device cannot be reached, as the ladder needs it: its symbol, and a token the
/// caller words (`device_untrusted`, `device_disconnected`…).
public struct DeviceSurfaceGuidance: Equatable, Hashable, Sendable {
    public var token: String
    public var systemImage: String

    public init(token: String, systemImage: String) {
        self.token = token
        self.systemImage = systemImage
    }
}

/// A physical device Trail does not use (yet): nothing opens until the user asks to use it, so the
/// surface follows the daemon's usage (pushed with the devices topic).
public struct DeviceSurfaceUsage: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case free
        case opening
        /// The user asked to stop using it; the daemon has not let go yet.
        case stopping
        case inUse
        case reconnecting
        case failed
    }

    public var state: State
    /// The code of the error that made the state `failed`.
    public var failureCode: String?
    /// The `reason` detail of that error, when it named one.
    public var failureReason: String?
    /// Between the click on Use and the daemon's first word about it.
    public var isRequestingUse: Bool
    /// Another Trail holds the device.
    public var holder: DeviceSurfaceHolder?
    /// Gone with no route that comes back by itself: why, while the use request waits for the plug.
    public var disconnectedGuidance: DeviceSurfaceGuidance?
    /// The route the device is reached by now.
    public var route: DeviceSurfaceRoute

    public init(
        state: State,
        failureCode: String? = nil,
        failureReason: String? = nil,
        isRequestingUse: Bool = false,
        holder: DeviceSurfaceHolder? = nil,
        disconnectedGuidance: DeviceSurfaceGuidance? = nil,
        route: DeviceSurfaceRoute = .usb
    ) {
        self.state = state
        self.failureCode = failureCode
        self.failureReason = failureReason
        self.isRequestingUse = isRequestingUse
        self.holder = holder
        self.disconnectedGuidance = disconnectedGuidance
        self.route = route
    }
}

/// The other Trail that drives the device. A development build names its executable (which
/// worktree holds it); every build names its data folder.
public struct DeviceSurfaceHolder: Equatable, Hashable, Sendable {
    public var executable: String?
    public var dataHome: String

    public init(executable: String? = nil, dataHome: String) {
        self.executable = executable
        self.dataHome = dataHome
    }

    /// A data folder as a person tells it apart: the home folder as `~`, a long path by its last
    /// two folders.
    public static func folderName(_ path: String, home: String?) -> String {
        let abbreviated = if let home, path.hasPrefix(home) { "~" + path.dropFirst(home.count) } else { path }
        guard abbreviated.count > 40 else { return abbreviated }
        return URL(fileURLWithPath: path).pathComponents.suffix(2).joined(separator: "/")
    }
}

/// What a client knows about a device, as the ladder reads it.
public struct DeviceSurfaceInput: Equatable, Sendable {
    public enum Power: Equatable, Sendable {
        /// A new workspace waits for the previous one to let go.
        case idle
        case stopped
        /// A physical device Trail does not use: its usage decides the surface.
        case notInUse(DeviceSurfaceUsage)
        case starting
        case stopping
        case restarting
        /// Delete Device is running; the card covers the screen until the device leaves the list.
        case deleting
        case unavailable
        case failed(DeviceSurfaceFailure)
        case probing
        case inputUnavailable(DeviceSurfaceFailure)
        case ready
    }

    public enum Mirror: Equatable, Sendable {
        /// Not delivering yet: connecting or waiting for the first keyframe.
        case connecting
        case reconnecting(attempt: Int)
        case failed(DeviceSurfaceFailure)
        case closed
    }

    /// The device's Mac does not answer (the Desktop's own Mac always does).
    public var hostUnreachable: Bool
    public var power: Power
    /// The 3D scene of this device is cached and shows meanwhile, without a card over it.
    public var showsCachedFrame: Bool
    /// The kept 3D picture waited too long for the live video: it goes out of focus and says it prepares.
    public var cachedFrameIsOverdue: Bool
    public var isTakingOver: Bool
    public var holder: DeviceSurfaceHolder?
    /// The live screen of the Session the other Trail (`holder`, or the usage's) has is shown,
    /// watch-only: no card over it, the holder goes to the bottom pill.
    public var watchingOtherTrail: Bool
    /// A physical device that failed to open because it cannot be reached: why, instead of the
    /// generic failure.
    public var physicalGuidance: DeviceSurfaceGuidance?
    public var mirror: Mirror
    /// The mirror is down long enough to show it (`DeviceSurfaceTiming.mirrorPauseDelay`).
    public var mirrorPaused: Bool

    public init(
        hostUnreachable: Bool = false,
        power: Power,
        showsCachedFrame: Bool = false,
        cachedFrameIsOverdue: Bool = false,
        isTakingOver: Bool = false,
        holder: DeviceSurfaceHolder? = nil,
        watchingOtherTrail: Bool = false,
        physicalGuidance: DeviceSurfaceGuidance? = nil,
        mirror: Mirror = .connecting,
        mirrorPaused: Bool = false
    ) {
        self.hostUnreachable = hostUnreachable
        self.power = power
        self.showsCachedFrame = showsCachedFrame
        self.cachedFrameIsOverdue = cachedFrameIsOverdue
        self.isTakingOver = isTakingOver
        self.holder = holder
        self.watchingOtherTrail = watchingOtherTrail
        self.physicalGuidance = physicalGuidance
        self.mirror = mirror
        self.mirrorPaused = mirrorPaused
    }
}

extension DeviceSurface {
    /// The most pressing surface: the Mac, then the device, then the mirror. `nil` when nothing
    /// covers the screen (a client may still add its own, lower surfaces).
    public static func resolve(_ input: DeviceSurfaceInput) -> DeviceSurface? {
        if input.hostUnreachable { return .hostUnreachable }
        let keptPictureSurface: DeviceSurface? = input.cachedFrameIsOverdue ? .preparing : nil
        switch input.power {
        case .idle: return input.showsCachedFrame ? keptPictureSurface : .preparing
        case .stopped: return .off
        case let .notInUse(usage):
            return notInUse(usage, isTakingOver: input.isTakingOver, watching: input.watchingOtherTrail)
        case .starting: return .starting
        case .stopping: return .stopping
        // The card from the click until the device is back, on every platform: the Android
        // shutdown holds a still screen for seconds, so the mirror alone looks frozen.
        case .restarting: return .restarting
        case .deleting: return .deleting
        case .unavailable: return .unavailable
        case .failed, .probing, .inputUnavailable, .ready: break
        }
        // Another Trail drives the device: say who, and offer to take it over, instead of
        // reconnecting or failing. While its screen shows, nothing covers it (the bottom pill
        // says who and offers Take Over).
        if input.isTakingOver { return .takingOver }
        if let holder = input.holder { return input.watchingOtherTrail ? nil : .heldByOtherTrail(holder) }
        if case let .failed(failure) = input.power {
            if let guidance = input.physicalGuidance { return .physicalUnavailable(guidance) }
            return .workspaceFailed(failure)
        }
        if input.mirrorPaused {
            switch input.mirror {
            case let .reconnecting(attempt): return .reconnecting(attempt: attempt)
            case let .failed(failure):
                if failure.cameraPermissionRequired { return .cameraPermissionRequired(denied: false) }
                if failure.cameraPermissionDenied { return .cameraPermissionRequired(denied: true) }
                return failure.mediaSessionTaken ? .mirrorTaken : .mirrorLost(failure)
            case .closed: return .mirrorLost(nil)
            case .connecting:
                guard input.showsCachedFrame else { return .connecting }
                if let keptPictureSurface { return keptPictureSurface }
            }
        }
        if case .probing = input.power {
            if !input.showsCachedFrame { return .preparingInput }
            if let keptPictureSurface { return keptPictureSurface }
        }
        if case let .inputUnavailable(failure) = input.power { return .inputUnavailable(failure) }
        return nil
    }

    private static func notInUse(_ usage: DeviceSurfaceUsage, isTakingOver: Bool, watching: Bool) -> DeviceSurface? {
        if isTakingOver { return .takingOver }
        if let holder = usage.holder { return watching ? nil : .heldByOtherTrail(holder) }
        if usage.isRequestingUse { return .usageOpening }
        // Gone with no route that comes back by itself (it was on the cable alone): unavailable,
        // even while the use request waits for the plug.
        if let guidance = usage.disconnectedGuidance { return .physicalUnavailable(guidance) }
        switch usage.state {
        case .opening: return .usageOpening
        case .stopping: return .usageStopping
        case .reconnecting: return .usageReconnecting
        case .failed: return .usageFailed(code: usage.failureCode, reason: usage.failureReason)
        case .free, .inUse: return .connectedFree(usage.route)
        }
    }
}

/// How long a state must last before it shows, so a quick change never flashes.
public enum DeviceSurfaceTiming {
    /// Preparing shows only a spinner this long: a quick switch between devices never flashes a
    /// card; a longer wait still explains itself.
    public static let preparingCardDelay: Duration = .milliseconds(1500)
    /// A mirror drop shorter than this never shows a notice (nor blurs the screen).
    public static let mirrorPauseDelay: Duration = .milliseconds(400)

    /// Waits `delay` on `clock`: `true` when it elapsed, `false` when the wait was cancelled.
    public static func elapsed<C: Clock>(after delay: C.Duration, on clock: C) async -> Bool {
        do {
            try await clock.sleep(for: delay)
            return true
        } catch {
            MirrorLog.surface.debug("Device surface delay cancelled")
            return false
        }
    }

    public static func elapsed(after delay: Duration) async -> Bool {
        await elapsed(after: delay, on: ContinuousClock())
    }
}

extension View {
    /// Sets `isDue` once `isActive` has held for `delay`, and clears it as soon as it stops.
    public func deviceSurfaceDelay(isActive: Bool, after delay: Duration, isDue: Binding<Bool>) -> some View {
        task(id: isActive) {
            isDue.wrappedValue = false
            guard isActive else { return }
            if await DeviceSurfaceTiming.elapsed(after: delay) { isDue.wrappedValue = true }
        }
    }
}

/// The words of a surface, supplied by the app that renders it (the shared code carries none).
public struct DeviceSurfaceText {
    public var title: LocalizedStringResource
    public var detail: LocalizedStringResource?
    public var location: String?
    public var locationAccessibilityLabel: LocalizedStringResource?
    public var help: Text?

    public init(
        title: LocalizedStringResource,
        detail: LocalizedStringResource? = nil,
        location: String? = nil,
        locationAccessibilityLabel: LocalizedStringResource? = nil,
        help: Text? = nil
    ) {
        self.title = title
        self.detail = detail
        self.location = location
        self.locationAccessibilityLabel = locationAccessibilityLabel
        self.help = help
    }
}

/// A surface as a `CanvasNoticeContent`: its icon or spinner from the surface, its words,
/// accessory and actions from the caller. Put it in a `CanvasNotice`.
public struct DeviceSurfaceNoticeView<Actions: View, Accessory: View>: View {
    let surface: DeviceSurface
    let text: DeviceSurfaceText
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let actions: Actions

    public init(
        _ surface: DeviceSurface,
        text: DeviceSurfaceText,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder actions: () -> Actions
    ) {
        self.surface = surface
        self.text = text
        self.accessory = accessory()
        self.actions = actions()
    }

    public var body: some View {
        if let help = text.help {
            notice.help(help)
        } else {
            notice
        }
    }

    @ViewBuilder
    private var notice: some View {
        // No action means no actions row: its padding would change the notice's height.
        if surface.hasActions {
            CanvasNoticeContent(
                systemImage: surface.systemImage,
                showsProgress: surface.showsProgress,
                title: text.title,
                detail: text.detail,
                location: text.location,
                locationAccessibilityLabel: text.locationAccessibilityLabel
            ) { accessory } actions: { actions }
        } else {
            CanvasNoticeContent(
                systemImage: surface.systemImage,
                showsProgress: surface.showsProgress,
                title: text.title,
                detail: text.detail
            ) { accessory } actions: { EmptyView() }
        }
    }
}

extension DeviceSurfaceNoticeView where Accessory == EmptyView {
    public init(_ surface: DeviceSurface, text: DeviceSurfaceText, @ViewBuilder actions: () -> Actions) {
        self.init(surface, text: text, accessory: { EmptyView() }, actions: actions)
    }
}
