import AppKit
import Observation
import SwiftUI

/// The inspector's groups, chosen in the toolbar over the inspector column. One verb each: Device is how the device and app are set up, what the user chooses; Inspect is
/// what is on screen now; Interact is using the app other than by touch; Simulate is what the
/// world imposes; Observe is what happened over time.
enum InspectorGroup: String, CaseIterable, Identifiable, Hashable {
    case device
    case inspect
    case interact
    case simulate
    case observe

    var id: Self { self }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .device: "inspector.group.device"
        case .inspect: "inspector.group.inspect"
        case .interact: "inspector.group.interact"
        case .simulate: "inspector.group.simulate"
        case .observe: "inspector.group.observe"
        }
    }

    var systemImage: String {
        switch self {
        case .device: "iphone"
        case .inspect: "magnifyingglass"
        case .interact: "rectangle.and.hand.point.up.left"
        case .simulate: "slider.horizontal.3"
        case .observe: "waveform.path.ecg"
        }
    }

    var tools: [InspectorTool] {
        switch self {
        case .device: [.info, .applications, .permissions, .accessibilitySettings]
        case .inspect: [.accessibilityElements, .appData]
        case .interact: [.screenReader, .deepLinks]
        case .simulate: [.location, .camera, .microphone]
        case .observe: [.logs, .crashes, .network, .performance]
        }
    }

    /// The tools this device offers: the ones its provider reports no channel for are hidden. Network
    /// stays when the selected app's network is readable from its JavaScript (React Native over Metro),
    /// which needs no channel on the device.
    @MainActor
    func tools(availability: ToolAvailabilityController?, javaScriptNetwork: Bool = false) -> [InspectorTool] {
        guard let availability else { return tools }
        return tools.filter {
            Self.offers($0, hiddenByDevice: availability.hides($0), javaScriptNetwork: javaScriptNetwork)
        }
    }

    /// A tool the device has no channel for is hidden, except Network for an app whose network its
    /// JavaScript reports.
    static func offers(_ tool: InspectorTool, hiddenByDevice: Bool, javaScriptNetwork: Bool) -> Bool {
        if tool == .network, javaScriptNetwork { return true }
        return !hiddenByDevice
    }
}

enum InspectorTool: String, CaseIterable, Identifiable, Hashable {
    case info
    case applications
    case permissions
    case accessibilitySettings
    case accessibilityElements
    case appData
    case screenReader
    case deepLinks
    case location
    case camera
    case microphone
    case logs
    case crashes
    case network
    case performance

    var id: Self { self }

    var group: InspectorGroup {
        InspectorGroup.allCases.first { $0.tools.contains(self) } ?? .device
    }

    /// The daemon capabilities the tool needs (tool capability report). The tool is hidden when the
    /// device reports all of them `physical_unsupported`; none means it is always offered.
    var capabilityIDs: [String] {
        switch self {
        case .permissions: ["permissions"]
        case .camera: ["camera"]
        case .microphone: ["microphone"]
        case .location: ["location"]
        case .appData: ["appData"]
        case .network: ["network"]
        case .logs: ["logs"]
        case .performance: ["performance"]
        case .screenReader: ["screenReader"]
        case .accessibilitySettings, .accessibilityElements: ["accessibility"]
        case .info, .applications, .deepLinks, .crashes: []
        }
    }

    /// The operation the tool needs inside its capability, when the capability is shared: the
    /// accessibility settings and the accessibility tree are one `accessibility` capability.
    var requiredOperation: String? {
        self == .accessibilityElements ? "tree" : nil
    }

    /// Whether the tool reads the device's accessibility tree or settings (it holds the Runner's
    /// accessibility session while open).
    var usesAccessibility: Bool { self == .accessibilitySettings || self == .accessibilityElements }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .info: "inspector.info"
        case .applications: "inspector.applications"
        case .logs: "inspector.logs"
        case .crashes: "inspector.crashes"
        case .network: "inspector.network"
        case .appData: "inspector.app_data"
        case .performance: "inspector.performance"
        case .accessibilitySettings: "inspector.accessibility_settings"
        case .accessibilityElements: "inspector.accessibility_elements"
        case .screenReader: "inspector.screen_reader"
        case .location: "inspector.location"
        case .camera: "inspector.camera"
        case .microphone: "inspector.microphone"
        case .permissions: "inspector.permissions"
        case .deepLinks: "inspector.deep_links"
        }
    }

    /// The strip names the device's own reader: VoiceOver or TalkBack.
    func localizedTitle(platform: DesktopDevicePlatform?) -> LocalizedStringResource {
        guard self == .screenReader, let platform else { return localizedTitle }
        return platform.screenReaderName
    }

    var systemImage: String {
        switch self {
        case .info: "info.circle"
        case .applications: "square.grid.2x2"
        case .logs: "text.alignleft"
        case .crashes: "bolt.trianglebadge.exclamationmark"
        case .network: "network"
        case .appData: "cylinder.split.1x2"
        case .performance: "speedometer"
        case .accessibilitySettings: "textformat.size"
        case .accessibilityElements: "list.bullet.indent"
        case .screenReader: "speaker.wave.2.bubble"
        case .location: "location"
        case .camera: "camera"
        case .microphone: "microphone"
        case .permissions: "hand.raised"
        case .deepLinks: "link"
        }
    }
}

extension DesktopDevicePlatform {
    /// The platform's own screen reader, by its product name.
    var screenReaderName: LocalizedStringResource {
        switch self {
        case .iOS: "screen_reader.name.voiceover"
        case .android: "screen_reader.name.talkback"
        }
    }
}

extension InspectorTool {
    /// Whether the device of `workspace` offers the tool right now: its kind and last tool capability
    /// report decide it (`ToolAvailabilityController`), except Network for a React Native app.
    @MainActor
    func isOffered(by workspace: DeviceWorkspaceController) -> Bool {
        InspectorGroup.offers(
            self,
            hiddenByDevice: workspace.toolAvailability.hides(self),
            javaScriptNetwork: workspace.reactNative.offersJavaScriptNetwork
        )
    }
}

/// Which group and tool the inspector shows. Each group remembers its last tool, and each device
/// remembers the last tool picked on it: switching device restores that tool when
/// the device still offers it, and otherwise opens Device > Info, so a tool the new device has no
/// channel for (Camera on a physical iPhone) never mounts. Both survive relaunches.
@MainActor
@Observable
final class InspectorNavigation {
    private(set) var group: InspectorGroup
    private(set) var tool: InspectorTool
    /// The device the current tool belongs to; nil until a device is shown. The inspector mounts a
    /// tool only for the device it was resolved for.
    private(set) var deviceID: String?
    private var lastTools: [InspectorGroup: InspectorTool] = [:]
    private var toolsByDevice: [String: InspectorTool]

    @ObservationIgnored private let defaults: UserDefaults
    private static let toolKey = "inspectorTool"
    private static let deviceToolsKey = "inspectorToolByDevice"
    /// A device seen for the first time, or whose remembered tool it does not offer, opens here.
    static let defaultTool: InspectorTool = .info

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let tool = defaults.string(forKey: Self.toolKey).flatMap(InspectorTool.init(rawValue:)) ?? Self.defaultTool
        let stored = defaults.dictionary(forKey: Self.deviceToolsKey) as? [String: String] ?? [:]
        toolsByDevice = stored.compactMapValues(InspectorTool.init(rawValue:))
        self.tool = tool
        group = tool.group
        lastTools[tool.group] = tool
    }

    /// The tool remembered for a device, if any.
    func rememberedTool(for deviceID: String) -> InspectorTool? {
        toolsByDevice[deviceID]
    }

    /// Moves the inspector to another device, synchronously: its remembered tool when `offers` accepts
    /// it, else Device > Info. Does nothing when the device is already the current one.
    func switchDevice(to deviceID: String, offers: (InspectorTool) -> Bool) {
        guard deviceID != self.deviceID else { return }
        self.deviceID = deviceID
        let remembered = toolsByDevice[deviceID]
        let next = remembered.flatMap { offers($0) ? $0 : nil } ?? Self.defaultTool
        tool = next
        group = next.group
        lastTools = [next.group: next]
    }

    func select(_ group: InspectorGroup) {
        select(lastTools[group] ?? group.tools[0])
    }

    func select(_ tool: InspectorTool) {
        self.tool = tool
        group = tool.group
        lastTools[tool.group] = tool
        defaults.set(tool.rawValue, forKey: Self.toolKey)
        if let deviceID {
            toolsByDevice[deviceID] = tool
            defaults.set(toolsByDevice.mapValues(\.rawValue), forKey: Self.deviceToolsKey)
        }
    }
}
