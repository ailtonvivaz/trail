import Foundation
import Observation
import TrailClient
import TrailMirror

enum InstanceWait {
    case opening, picture
}

/// A card keeps its identity from the drop through the first frame. The daemon alone supplies
/// the live target. Never associate two launches by file, application, platform or arrival order.
@MainActor @Observable
final class InstanceCard: Identifiable {
    let id: UUID
    let file: URL?
    let requestedPort: UInt16?
    let requestedSound: Bool?
    let requestedMetro: Bool
    let requestedFoldable: Bool
    let requestedOffline: Bool?
    let batch: UUID?
    let createdAt = ContinuousClock.now
    private(set) var instance: AppInstance?
    private(set) var expectedID: String?
    private(set) var ordinal: Int?
    var error: PresentationError?
    var cancelling = false

    init(
        id: UUID = UUID(), file: URL? = nil, requestedPort: UInt16? = nil,
        requestedSound: Bool? = nil, requestedMetro: Bool = false, requestedFoldable: Bool = false,
        requestedOffline: Bool? = nil, batch: UUID? = nil
    ) {
        self.requestedSound = requestedSound
        self.requestedPort = requestedPort
        self.requestedMetro = requestedMetro
        self.requestedFoldable = requestedFoldable
        self.requestedOffline = requestedOffline
        self.batch = batch
        self.id = id
        self.file = file
    }

    var deviceID: String? { instance?.deviceID }
    var usesFoldable: Bool { instance?.operations.contains("get_fold") ?? requestedFoldable }
    var isOffline: Bool? { instance?.offline ?? requestedOffline }
    var applicationID: String? { instance?.applicationID }
    var isAndroid: Bool { instance.map { $0.platform == .android } ?? (file?.pathExtension == "apk") }
    var platform: DeviceFilter.Platform { isAndroid ? .android : .iOS }
    /// What filters and numbers the card: the same identifier on iOS and Android is two apps.
    var appKey: String? { applicationID.map { FilterChoice.appKey($0, on: platform) } }
    var isOpening: Bool { instance == nil && error == nil }
    var isDiscarding: Bool { cancelling || instance?.state == .discarding }
    var canExpand: Bool { instance?.state == .ready && !cancelling }

    func expect(_ deviceID: String) { expectedID = deviceID }

    func attach(_ instance: AppInstance, ordinal: Int) {
        if self.instance != instance { self.instance = instance }
        if self.ordinal != ordinal { self.ordinal = ordinal }
        if expectedID != instance.id { expectedID = instance.id }
    }
}

/// Presentation and selection of a window's app grid. Workspaces and the instances observation
/// outlive the grid, so closing the inspector, filtering and moving a card never reopen an app.
@MainActor @Observable
final class InstanceBoard {
    private(set) var cards: [InstanceCard] = []
    private(set) var selection: Set<UUID> = []
    private(set) var focused: UUID?
    private(set) var lastBatch: Set<UUID> = []
    var height = 304.0
    var presentingCreator = false
    var filterPresented = false
    var applications: Set<String> = []
    var platform: DeviceFilter.Platform = .all
    var pendingDiscard: [String] = []
    var pendingRelaunch: String?
    @ObservationIgnored private var ordinals: [String: Int] = [:]
    @ObservationIgnored private var anchor: UUID?
    /// Apps that already came and went, whose opening response may still be on its way.
    @ObservationIgnored private var ended: Set<String> = []

    var hasFilters: Bool { !applications.isEmpty || platform != .all }
    var shown: [InstanceCard] {
        cards.filter { item in
            platform.includes(isAndroid: item.isAndroid)
                && (applications.isEmpty || item.appKey.map(applications.contains) == true)
        }
    }
    var selected: [InstanceCard] { shown.filter { selection.contains($0.id) } }
    var single: InstanceCard? { selection.count == 1 ? selected.first : nil }
    var expanded: InstanceCard? { focused.flatMap(card) }

    func card(_ id: UUID) -> InstanceCard? { cards.first { $0.id == id } }
    func card(deviceID: String) -> InstanceCard? { cards.first { $0.deviceID == deviceID } }

    func begin(_ builds: [DesktopAppState.OpeningAppBuild]) {
        clearFilters()
        focused = nil
        filterPresented = false
        lastBatch = Set(builds.map(\.id))
        let batch = UUID()
        cards.append(contentsOf: builds.map {
            InstanceCard(id: $0.id, file: $0.file, requestedPort: $0.loopbackPort, requestedSound: $0.deviceSound, requestedMetro: $0.metro, requestedFoldable: $0.foldable,
                         requestedOffline: $0.offline, batch: batch)
        })
    }

    /// Either the response or the push can arrive first. Only the latter authorizes a screen.
    /// False when the app ended before its response arrived: the card says so, or leaves if it was cancelled.
    @discardableResult
    func received(_ instance: AppInstance, for id: UUID) -> Bool {
        guard let item = card(id) else { return false }
        if ended.contains(instance.id) {
            item.error = PresentationError.map(TrailClientError(
                code: .deviceNotFound, message: "The app instance ended.",
                details: [.init(key: "reason", value: "instance_ended")]
            ))
            if item.cancelling { dismiss(item) }
            return false
        }
        item.expect(instance.id)
        guard let published = card(deviceID: instance.id), published !== item,
              let current = published.instance, let ordinal = published.ordinal else { return true }
        item.attach(current, ordinal: ordinal)
        if selection.remove(published.id) != nil { selection.insert(id) }
        if focused == published.id { focused = id }
        if anchor == published.id { anchor = id }
        cards.removeAll { $0 === published }
        if let batch = item.batch { orderNumbers(in: [batch]) }
        return true
    }

    /// Concurrent opens finish in any order. Assign only the numbers reserved for this
    /// drop in card order, without moving a running copy or reusing a discarded number.
    private func orderNumbers(in batches: Set<UUID>) {
        guard !batches.isEmpty else { return }
        let local = cards.filter { $0.ordinal != nil && $0.batch.map(batches.contains) == true }
        for group in Dictionary(grouping: local, by: \.batch).values {
            for siblings in Dictionary(grouping: group, by: \.appKey).values where siblings.count > 1 {
                let numbers = siblings.compactMap(\.ordinal).sorted()
                for (item, number) in zip(siblings, numbers) where item.ordinal != number {
                    if let instance = item.instance { item.attach(instance, ordinal: number) }
                }
            }
        }
    }

    func reconcile(_ instances: [AppInstance]) {
        let current = Set(instances.map(\.id))
        ended.formUnion(cards.compactMap(\.deviceID).filter { !current.contains($0) })
        cards.removeAll { item in item.deviceID.map { !current.contains($0) } ?? false }
        var byID: [String: InstanceCard] = [:]
        for item in cards {
            if let key = item.expectedID { byID[key] = item }
        }
        var changedBatches: Set<UUID> = []
        for instance in instances {
            let item: InstanceCard
            if let existing = byID[instance.id] {
                item = existing
            } else {
                item = InstanceCard()
                cards.append(item)
            }
            let key = FilterChoice.appKey(instance.applicationID, on: instance.platform == .android ? .android : .iOS)
            if item.ordinal == nil {
                ordinals[key, default: 0] += 1
                if let batch = item.batch { changedBatches.insert(batch) }
            }
            item.attach(instance, ordinal: item.ordinal ?? ordinals[key, default: 1])
        }
        orderNumbers(in: changedBatches)
        applications.formIntersection(cards.compactMap(\.appKey))
        pendingDiscard.removeAll { !current.contains($0) }
        if let pendingRelaunch, card(deviceID: pendingRelaunch)?.canExpand != true {
            self.pendingRelaunch = nil
        }
        constrainSelection()
    }

    func dismiss(_ item: InstanceCard) {
        guard item.instance == nil else { return }
        cards.removeAll { $0 === item }
        constrainSelection()
    }

    /// The requests that fed these cards are gone. An app that still opens returns through the feed.
    func dismissOpening() {
        cards.removeAll(where: \.isOpening)
        constrainSelection()
    }

    func clearFilters() {
        applications.removeAll()
        platform = .all
    }

    func constrainSelection() {
        let visible = Set(shown.map(\.id))
        selection.formIntersection(visible)
        if let anchor, !visible.contains(anchor) { self.anchor = nil }
        if let focused, !visible.contains(focused) || card(focused)?.canExpand != true { self.focused = nil }
    }

    func reveal(_ deviceID: String) {
        guard let item = card(deviceID: deviceID) else { return }
        if !shown.contains(where: { $0 === item }) { clearFilters() }
        if focused != item.id { focused = nil }
        select(item)
    }

    func select(_ item: InstanceCard, extending: Bool = false, toggling: Bool = false) {
        let rows = shown
        guard let index = rows.firstIndex(where: { $0 === item }) else { return }
        if extending, let anchor, let start = rows.firstIndex(where: { $0.id == anchor }) {
            let range = Set(rows[min(index, start)...max(index, start)].map(\.id))
            selection = toggling ? selection.union(range) : range
        } else {
            anchor = item.id
            if toggling {
                if !selection.insert(item.id).inserted { selection.remove(item.id) }
            } else {
                selection = [item.id]
            }
        }
    }

    func selectAll() {
        selection = Set(shown.map(\.id))
        anchor = shown.first?.id
    }

    func deselect() {
        selection.removeAll()
        anchor = nil
        focused = nil
    }

    func expand(_ item: InstanceCard) {
        guard item.canExpand, shown.contains(where: { $0 === item }) else { return }
        select(item)
        focused = item.id
    }

    func showGrid() { focused = nil }

    /// A click that establishes the selection is consumed by the grid. Input is installed only
    /// for the next event, never during a mouse-down that started on another card.
    func acceptsInput(on item: InstanceCard) -> Bool {
        item.canExpand && selection == [item.id] && (focused == nil || focused == item.id)
    }

    /// Many apps run at once, so only the card in use shows every picture. The others only need
    /// to tell what their app is doing.
    func maximumFramesPerSecond(for item: InstanceCard) -> Int? {
        acceptsInput(on: item) ? nil : 1
    }

    /// A card nobody can see needs no video and keeps its last picture.
    func hiddenReason(inView: Bool) -> MirrorHiddenReason? {
        if focused != nil { return .covered }
        return inView ? nil : .scrolledAway
    }

    /// What a card without a picture waits for. One out of view asked for none, so it waits for nothing.
    func wait(for item: InstanceCard, inView: Bool) -> InstanceWait? {
        if item.isOpening { return .opening }
        return hiddenReason(inView: inView) == nil ? .picture : nil
    }
}
