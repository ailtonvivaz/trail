import SwiftUI

/// Generic deck of dismissible cards, (constants as designed). First use: the sidebar
/// footer offers; any list of cards shown one at a time can use it.
///
/// Rest: the front card, then up to two bands below it, each level 8 pt lower and 5% smaller
/// (anchored at the bottom) and 1% toned (white in Dark, black in Light); the deck reserves the
/// bands' height. Pager under the deck only with two or more cards (with one, the deck collapses, animated). Next: the front card moves up 60% of its height dimming to
/// 35% (tween), then in one spring it takes the rear slot (the z switch is instant) and brightens
/// while the others step up. Previous is the reverse with the rear card. Dismiss: the card flies off
/// to the trailing side, the others step up; the last one takes the group with it. Reduce Motion:
/// fades only, the order swaps while invisible.
struct CardDeck<Item: Identifiable, Card: View>: View {
    var items: [Item]
    /// Corner radius of the cards (the bands' tone is drawn in the same shape).
    var cornerRadius: Double = 10
    /// Forgets a dismissed card (called when its flight ends, already out of sight).
    var dismiss: (Item.ID) -> Void
    /// Draws one card; the closure it receives flies the card out (wire it to the card's ×).
    @ViewBuilder var card: (Item, _ dismiss: @escaping () -> Void) -> Card

    /// Card ids, front first. Reconciled with `items` on every read (`liveOrder`).
    @State private var order: [Item.ID] = []
    /// The card in the out phase of a page, and its scale there.
    @State private var lift: (id: Item.ID, scale: Double)?
    /// Side of the card-in-hand lift: +1 right (buttons), or the side the card was dragged to.
    @State private var liftSide = 1.0
    /// Dismissed cards on their way out; the model forgets them when the flight ends.
    @State private var flying: Set<Item.ID> = []
    /// Reduce Motion: cards faded out while the order swaps.
    @State private var hidden: Set<Item.ID> = []
    /// Reduce Motion: the order swap applies without animation.
    @State private var instant = false
    @State private var busy = false
    @State private var leaving = false
    @State private var dragX = 0.0
    @State private var dragging = false
    /// Interactive drag: 0…1 progress of the lift, the side it goes to, and "already completed".
    @State private var dragProgress = 0.0
    @State private var dragSide = 1.0
    @State private var dragDone = false
    @State private var heights: [Item.ID: Double] = [:]
    @State private var widths: [Item.ID: Double] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    private var isDark: Bool { colorScheme == .dark }
    private var toneColor: Color { isDark ? Color.white : Color.black }

    private static var travel: Double { 0.6 }
    private static var minOpacity: Double { 0.35 }
    /// Cards in hand: on the way out the card also moves right (fraction of its width) and tilts
    /// clockwise around its bottom centre; small enough that the corner stays inside the sidebar.
    private static var travelRight: Double { 0.03 }
    private static var tilt: Double { 4.0 }
    /// Drag distance for the full lift, and how much of the horizontal drag the card tracks.
    private static var scrub: Double { 90.0 }
    private static var follow: Double { 0.4 }
    private static var levelDrop: Double { 8.0 }
    private static var levelShrink: Double { 0.05 }
    /// Tone per level behind: white in Dark, black in Light (1%, no shadow).
    private static var levelDim: Double { 0.01 }
    private static var maxLevel: Int { 2 }

    private struct Pose: Equatable {
        var x = 0.0
        var y = 0.0
        var scale = 1.0
        var rotation = 0.0
        var opacity = 1.0
        var dim = 0.0
    }

    private var spring: Animation { .spring(duration: 0.35, bounce: 0) }
    private var outTween: Animation { .timingCurve(0.2, 0.6, 0.35, 1, duration: 0.22) }
    private var fade: Animation { .easeInOut(duration: 0.18) }

    private var liveOrder: [Item.ID] {
        let ids = items.map(\.id).filter { !flying.contains($0) }
        let known = order.filter(ids.contains)
        return known + ids.filter { !known.contains($0) }
    }

    var body: some View {
        let live = liveOrder
        let levels = max(min(live.count, Self.maxLevel + 1) - 1, 0)
        let pages = live.count > 1
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                ForEach(items) { item in
                    deckCard(item, position: live.firstIndex(of: item.id))
                }
            }
            // The bands hang below the front card: the deck reserves their height.
            .padding(.bottom, Self.levelDrop * Double(levels))
            .animation(reduceMotion ? nil : spring, value: levels)
            if pages {
                pager(live).transition(.opacity)
            }
        }
        .padding([.horizontal, .top], 8)
        // One card: no pager and no space kept for it, so the card sits right above what follows.
        .padding(.bottom, pages ? 0 : 6)
        .animation(reduceMotion ? fade : spring, value: pages)
        .opacity(leaving ? 0 : 1)
        .offset(y: leaving && !reduceMotion ? 30 : 0)
        .animation(.easeOut(duration: 0.25), value: leaving)
        // Clips the dismissed card at the sidebar's edges, not the card that lifts over the list.
        .mask { Rectangle().padding(.vertical, -1000) }
    }

    private func deckCard(_ item: Item, position: Int?) -> some View {
        let pose = pose(item.id, position: position)
        let isFront = position == 0
        let shape = RoundedRectangle(cornerRadius: cornerRadius)
        return card(item, { dismissCard(item.id) })
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                heights[item.id] = $0.height
                widths[item.id] = $0.width
            }
            // CSS brightness(1 − d) multiplies every channel: the same as the tone at alpha d on top.
            .overlay { shape.fill(toneColor.opacity(pose.dim)).allowsHitTesting(false) }
            .opacity(pose.opacity)
            .animation(opacityAnimation(item.id), value: pose.opacity)
            .rotationEffect(.degrees(pose.rotation), anchor: .bottom)
            .scaleEffect(pose.scale, anchor: .bottom)
            .offset(x: pose.x, y: pose.y)
            .animation(motionAnimation(item.id, isFront: isFront), value: pose)
            // Not animatable: the order switch is instant, at the far point of the travel.
            .zIndex(flying.contains(item.id) ? 20 : Double(10 - (position ?? 10)))
            .allowsHitTesting(isFront && lift == nil)
            .accessibilityHidden(!isFront)
            .gesture(isFront ? drag : nil)
    }

    private func pose(_ id: Item.ID, position: Int?) -> Pose {
        if flying.contains(id) {
            return reduceMotion ? Pose(opacity: 0) : Pose(x: 280, rotation: 10, opacity: 0)
        }
        let position = position ?? 0
        let level = Double(min(position, Self.maxLevel))
        var pose = Pose(y: Self.levelDrop * level, scale: 1 - Self.levelShrink * level,
                        opacity: position > Self.maxLevel ? 0 : 1, dim: Self.levelDim * level)
        if position == 0 && (dragging || dragProgress > 0) {
            // The drag scrubs the lift (up, side, tilt, dim) and the card tracks 40% of the pointer.
            let p = dragProgress
            pose.y = -(heights[id] ?? 0) * Self.travel * p
            pose.x = (widths[id] ?? 0) * Self.travelRight * dragSide * p + dragX * Self.follow
            pose.rotation = Self.tilt * dragSide * p
            pose.opacity = 1 - (1 - Self.minOpacity) * p
        }
        if let lift, lift.id == id {
            pose.y = -(heights[id] ?? 0) * Self.travel
            pose.x = (widths[id] ?? 0) * Self.travelRight * liftSide
            pose.rotation = Self.tilt * liftSide
            pose.scale = lift.scale
            pose.opacity = Self.minOpacity
        }
        if hidden.contains(id) { pose.opacity = 0 }
        return pose
    }

    /// The animation follows the card's role in the state being rendered: no shared transaction.
    private func motionAnimation(_ id: Item.ID, isFront: Bool) -> Animation? {
        if reduceMotion || (dragging && isFront) { return nil }
        if flying.contains(id) { return .timingCurve(0.4, 0, 1, 1, duration: 0.3) }
        if lift?.id == id { return outTween }
        return spring
    }

    private func opacityAnimation(_ id: Item.ID) -> Animation? {
        guard reduceMotion else { return motionAnimation(id, isFront: false) }
        return instant ? nil : fade
    }

    private func pager(_ live: [Item.ID]) -> some View {
        let shown = items.filter { !flying.contains($0.id) }
        let index = shown.firstIndex { $0.id == live.first } ?? 0
        return HStack(spacing: 4) {
            Button { page(-1) } label: {
                Label("sidebar.footer.previous", systemImage: "chevron.left").labelStyle(.iconOnly)
                    .padding(.horizontal, 6).padding(.vertical, 2).contentShape(Rectangle())
            }
            Text("sidebar.footer.page \(index + 1) \(shown.count)")
                .monospacedDigit()
            Button { page(1) } label: {
                Label("sidebar.footer.next", systemImage: "chevron.right").labelStyle(.iconOnly)
                    .padding(.horizontal, 6).padding(.vertical, 2).contentShape(Rectangle())
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    /// The drag scrubs the card-in-hand lift; at full progress it completes by itself (no release needed),
    /// released earlier it springs home.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                guard !busy, !dragDone, liveOrder.count > 1 else { return }
                let dx = value.translation.width
                dragging = true
                dragSide = dx < 0 ? -1 : 1
                dragX = min(max(dx, -Self.scrub), Self.scrub)
                dragProgress = min(abs(dx) / Self.scrub, 1)
                if dragProgress >= 1 { completeDrag() }
            }
            .onEnded { _ in
                dragDone = false
                guard dragging else { return }
                dragging = false
                dragX = 0
                dragProgress = 0
            }
    }

    /// Far point reached while dragging: the card goes to the back in one spring, as after the button's tween.
    private func completeDrag() {
        dragDone = true
        dragging = false
        busy = true
        order = liveOrder
        order.append(order.removeFirst())
        dragX = 0
        dragProgress = 0
        busy = false
    }

    private func page(_ delta: Int, side: Double = 1) {
        let live = liveOrder
        guard !busy, live.count > 1 else { return }
        busy = true
        order = live
        let front = live[0]
        let moving = delta > 0 ? front : live[live.count - 1]
        let swap = {
            if delta > 0 { order.append(order.removeFirst()) } else { order.insert(order.removeLast(), at: 0) }
        }
        Task { @MainActor in
            if reduceMotion {
                hidden = [front]
                try? await Task.sleep(for: .seconds(0.18))
                instant = true
                swap()
                hidden = [front, order[0]]
                try? await Task.sleep(for: .milliseconds(30))
                instant = false
                hidden = []
            } else {
                // Out: a tween, so it ends exactly at the travel point; the spring back starts there.
                liftSide = side
                lift = (moving, delta > 0 ? 1 : 0.97)
                try? await Task.sleep(for: .seconds(0.22))
                swap()
                lift = nil
            }
            dragX = 0
            busy = false
        }
    }

    private func dismissCard(_ id: Item.ID) {
        guard !busy, !flying.contains(id) else { return }
        order = liveOrder.filter { $0 != id }
        flying.insert(id)
        if order.isEmpty { leaving = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(0.3))
            // Already out of sight: the model drops it with nothing left to animate.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss(id) }
            flying.remove(id)
        }
    }
}
