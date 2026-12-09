import Foundation

/// What a device list needs to know about a device to filter, search and order it: the Desktop's
/// `DesktopDevice` and the iPhone and iPad client's `RemoteDevice` both conform.
public protocol DeviceListEntry: Identifiable {
    var name: String { get }
    var isAndroid: Bool { get }
    /// The platform's runtime identifier ("com.apple.CoreSimulator.SimRuntime.iOS-27-2",
    /// "Android 16"), when it has one.
    var runtime: String? { get }
    /// Every identifier a search matches besides the name and runtime (the device's id, the
    /// reference people copy).
    var searchIdentifiers: [String] { get }
    /// The id the list order falls back on.
    var orderID: String { get }
}

/// The platform scope and search the device lists share, the same on both clients.
public struct DeviceFilter: Equatable, Sendable {
    public enum Platform: String, CaseIterable, Hashable, Sendable {
        case all
        case iOS
        case android

        public func includes(isAndroid: Bool) -> Bool {
            switch self {
            case .all: true
            case .iOS: !isAndroid
            case .android: isAndroid
            }
        }
    }

    public var platform: Platform
    public var query: String

    public init(platform: Platform = .all, query: String = "") {
        self.platform = platform
        self.query = query
    }

    public func apply<Device: DeviceListEntry>(to devices: [Device]) -> [Device] {
        let terms = Self.searchTerms(in: query)
        return devices
            .enumerated()
            .filter { _, device in
                platform.includes(isAndroid: device.isAndroid) && Self.matches(device, terms: terms)
            }
            .sorted { lhs, rhs in Self.areInStableOrder(lhs, rhs) }
            .map(\.element)
    }

    public func adjacentDeviceID<Device: DeviceListEntry>(
        to currentID: Device.ID?,
        offset: Int,
        in devices: [Device]
    ) -> Device.ID? {
        let ordered = apply(to: devices)
        guard !ordered.isEmpty else { return nil }
        guard let currentID,
              let currentIndex = ordered.firstIndex(where: { $0.id == currentID })
        else {
            return offset < 0 ? ordered.last?.id : ordered.first?.id
        }
        let nextIndex = (currentIndex + offset % ordered.count + ordered.count) % ordered.count
        return ordered[nextIndex].id
    }

    private static func matches(_ device: some DeviceListEntry, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return true }
        let identifiers = device.searchIdentifiers.flatMap { [$0, $0.removingPercentEncoding] }
        let searchable = ([device.name] + identifiers + [device.runtime, DeviceRuntimeName.display(device.runtime)])
            .compactMap { $0 }
            .map(normalizedSearchText)
            .joined(separator: " ")
        return terms.allSatisfy(searchable.contains)
    }

    private static func areInStableOrder<Device: DeviceListEntry>(
        _ lhs: EnumeratedSequence<[Device]>.Element,
        _ rhs: EnumeratedSequence<[Device]>.Element
    ) -> Bool {
        let lhsKey = orderKey(lhs.element), rhsKey = orderKey(rhs.element)
        if DeviceListOrder.areInOrder(lhsKey, rhsKey) { return true }
        if DeviceListOrder.areInOrder(rhsKey, lhsKey) { return false }
        return lhs.offset < rhs.offset
    }

    private static func orderKey(_ device: some DeviceListEntry) -> DeviceListOrder.Key {
        DeviceListOrder.Key(isAndroid: device.isAndroid, name: device.name, runtime: device.runtime, id: device.orderID)
    }

    private static func searchTerms(in query: String) -> [String] {
        normalizedSearchText(query)
            .split(whereSeparator: \Character.isWhitespace)
            .map(String.init)
    }

    private static func normalizedSearchText(_ value: String) -> String {
        DeviceListOrder.normalized(value)
    }
}
