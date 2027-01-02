import SwiftUI
import TrailClient
import TrailMirror

/// What a row about an app instance engine says, the same in Settings and the welcome window.
struct InstanceEngineContent {
    enum Action: Equatable { case install, update, remove }

    var identity: String
    var symbol: String
    var tint: Color
    var detail: LocalizedStringResource
    var failed = false
    var working = false
    var cancellable = false
    var action: Action?

    init(_ engine: InstanceEngine) {
        let name = engine.name
        let isIOS = engine.platform == .ios
        switch engine.state {
        case .unavailable:
            self.init("unavailable", "minus.circle", .secondary, "instance_engine.unavailable \(name)")
        case .missing:
            self.init(
                "missing", "arrow.down.circle", .secondary,
                isIOS ? "instance_engine.missing.ios" : "instance_engine.missing.android", action: .install
            )
        case .outdated:
            self.init("outdated", "arrow.up.circle", .secondary, "instance_engine.outdated \(name)", action: .update)
        case .damaged:
            self.init("damaged", "trail.warning-fill", .orange, "instance_engine.damaged \(name)", action: .install)
        case let .installed(removable):
            self.init(
                "installed", "trail.success-fill", .green,
                isIOS ? "instance_engine.installed.ios" : "instance_engine.installed.android",
                action: removable ? .remove : nil
            )
        case .installing:
            self.init("installing", "instance_engine.installing \(name)", cancellable: true)
        case .updating:
            self.init("updating", "instance_engine.updating \(name)", cancellable: true)
        case .removing:
            self.init("removing", "instance_engine.removing \(name)", cancellable: false)
        case .cancelling:
            self.init("cancelling", "platform_setup.cancelling", cancellable: false)
        case let .failed(failure):
            self.init(
                "failed.\(failure.rawValue)", "trail.alert-fill", .red, Self.failure(failure),
                failed: true, action: .install
            )
        }
    }

    var actionTitle: LocalizedStringResource? {
        switch action {
        case .install: "settings.platforms.ios.microphone.install"
        case .update: "settings.platforms.ios.microphone.update"
        case .remove: "settings.platforms.ios.microphone.remove"
        case nil: nil
        }
    }

    private static func failure(_ failure: TrailPlatformSetupFailureClass) -> LocalizedStringResource {
        switch failure {
        case .network: "platform_setup.failed.network"
        case .server: "instance_engine.failed.server"
        case .timeout: "instance_engine.failed.timeout"
        case .disk: "platform_setup.failed.disk"
        case .integrity: "platform_setup.failed.integrity"
        case .inUse: "instance_engine.failed.in_use"
        case .tool, .unknown: "platform_setup.failed.unknown"
        }
    }

    private init(
        _ identity: String, _ symbol: String, _ tint: Color, _ detail: LocalizedStringResource,
        failed: Bool = false, action: Action? = nil
    ) {
        self.identity = identity
        self.symbol = symbol
        self.tint = tint
        self.detail = detail
        self.failed = failed
        self.action = action
    }

    private init(_ identity: String, _ detail: LocalizedStringResource, cancellable: Bool) {
        self.init(identity, "arrow.down.circle.fill", .accentColor, detail)
        working = true
        self.cancellable = cancellable
    }
}
