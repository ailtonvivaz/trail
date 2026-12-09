import Foundation
import Observation

/// What the device sidebar shows: the search field over the list and the filter button in the
/// toolbar (AppKit) both write here, the list (SwiftUI) reads it. Platform and grouping persist.
@MainActor
@Observable
public final class DeviceSidebarFilter {
    private static let platformKey = "sidebar.platformFilter"
    private static let groupKey = "sidebar.groupByAvailability"

    public var query = ""
    public var platform: DeviceFilter.Platform {
        didSet { defaults.set(platform.rawValue, forKey: Self.platformKey) }
    }
    public var groupByAvailability: Bool {
        didSet { defaults.set(groupByAvailability, forKey: Self.groupKey) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        platform = defaults.string(forKey: Self.platformKey).flatMap(DeviceFilter.Platform.init) ?? .all
        groupByAvailability = defaults.object(forKey: Self.groupKey) as? Bool ?? true
    }

    public var filter: DeviceFilter { DeviceFilter(platform: platform, query: query) }
    public var isFiltering: Bool { platform != .all }
}
