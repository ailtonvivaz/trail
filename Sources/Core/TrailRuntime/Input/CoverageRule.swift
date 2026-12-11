/// The one rule for "is this element covered?": the tap targeting (`ElementQuery`) and the
/// canonical accessibility tree's `standard` detail both ask it, so a tap refused as `covered` and
/// an element the tree leaves out as covered are the same element.
///
/// Elements come in source pre-order, where later means drawn on top (the usual hit-test
/// rule). An element is covered when a later element outside its own subtree, one that takes
/// input, holds the point that would activate it (its activation point, or the center of its
/// frame).
///
/// Two surfaces cover as one piece, so the cover is what the eye sees: the system keyboard (every
/// element of it, by identity: `keyboardMembers`, joined by `joiningKeyboard`) and a bar of
/// sibling tabs. A tab bar draws its background across the
/// gaps between its tabs (a production app's glass tab bar, iOS 26) and that background is in no accessibility
/// tree, nor in the platform hit-test (measured: the hit-test at a button under the
/// glass bar answers the button). So each tab covers with the box that joins it to its sibling tabs.
///
/// A bar of fixed chrome (`markingBars`) covers with its whole frame, and covers what scrolls under
/// it even when the tree lists it first: iOS lists a navigation bar before the content it is drawn
/// over (measured on the native sample, iOS 27.2: a row scrolled under the inline title bar
/// was "actionable" and the tap landed on the bar).
public enum CoverageRule {
    public struct Item: Sendable, Hashable {
        /// Nil when the source gave no frame: such an element neither covers nor is covered.
        public let frame: ScreenRect?
        public let activationPoint: ScreenPoint?
        public let depth: Int
        /// Takes input (an enabled control): only such an element can steal a tap.
        public let acts: Bool
        /// Members of one surface (the tabs of one bar) never cover each other.
        public let surface: Int?
        /// The area the element covers others with: its frame, or the joined surface's box.
        public let coverFrame: ScreenRect?
        /// A bar of fixed chrome (`markingBars`): covers with its frame though it does not act itself.
        public let bar: Bool

        public init(
            frame: ScreenRect?,
            activationPoint: ScreenPoint?,
            depth: Int,
            acts: Bool,
            surface: Int? = nil,
            coverFrame: ScreenRect? = nil,
            bar: Bool = false
        ) {
            self.frame = frame
            self.activationPoint = activationPoint
            self.depth = depth
            self.acts = acts
            self.surface = surface
            self.coverFrame = coverFrame ?? frame
            self.bar = bar
        }

        func with(surface: Int?, coverFrame: ScreenRect?, acts: Bool? = nil, bar: Bool? = nil) -> Item {
            Item(
                frame: frame,
                activationPoint: activationPoint,
                depth: depth,
                acts: acts ?? self.acts,
                surface: surface,
                coverFrame: coverFrame,
                bar: bar ?? self.bar
            )
        }
    }

    /// Joins each bar of sibling tabs into one surface: tabs of one parent laid on one row (their
    /// vertical ranges overlap), two or more of them, cover with the box around the row and stop
    /// covering each other. A flat React Native tree puts the segmented tabs at the top and the tab
    /// bar at the bottom under one parent: two rows, two bars. `tabParent[i]` is the parent of item
    /// `i` when it is a tab, nil otherwise.
    ///
    /// An item of the bar need not report the tab role: a production app's tab bar (React Native, iOS) reports
    /// some of its items as `button` once signed in, beside the others as `tab`. `parent[i]` (the
    /// parent of every item) lets such a sibling join a bar of two or more tabs when it acts, lies
    /// inside the bar's row (within its top and bottom) and overlaps no tab: an item beside the
    /// tabs, never content under the bar (taller than the row, or crossing a tab).
    public static func joiningTabBars(_ items: [Item], tabParent: [Int?], parent: [Int?] = []) -> [Item] {
        guard tabParent.count == items.count else { return items }
        struct Bar {
            var minX: Double, minY: Double, maxX: Double, maxY: Double
            var members: [Int]
        }
        var bars: [Bar] = []
        var parentOfBar: [Int] = []
        for (position, parent) in tabParent.enumerated() {
            guard let parent, let frame = items[position].frame, !frame.isEmpty else { continue }
            let top = frame.y
            let bottom = frame.y + frame.height
            if let bar = bars.indices.first(where: {
                parentOfBar[$0] == parent && top < bars[$0].maxY && bottom > bars[$0].minY
            }) {
                bars[bar].minX = min(bars[bar].minX, frame.x)
                bars[bar].minY = min(bars[bar].minY, top)
                bars[bar].maxX = max(bars[bar].maxX, frame.x + frame.width)
                bars[bar].maxY = max(bars[bar].maxY, bottom)
                bars[bar].members.append(position)
            } else {
                bars.append(Bar(minX: frame.x, minY: top, maxX: frame.x + frame.width, maxY: bottom,
                                members: [position]))
                parentOfBar.append(parent)
            }
        }
        if parent.count == items.count {
            let tolerance = 1.0
            for index in bars.indices where bars[index].members.count >= 2 {
                let tabs = bars[index].members
                let row = (minY: bars[index].minY, maxY: bars[index].maxY)
                for position in items.indices where tabParent[position] == nil {
                    guard items[position].acts,
                          let owner = parent[position], owner == parentOfBar[index],
                          let frame = items[position].frame, !frame.isEmpty,
                          frame.y >= row.minY - tolerance,
                          frame.y + frame.height <= row.maxY + tolerance,
                          !tabs.contains(where: { tab in
                              guard let tabFrame = items[tab].frame else { return false }
                              return frame.x < tabFrame.x + tabFrame.width
                                  && tabFrame.x < frame.x + frame.width
                          })
                    else { continue }
                    bars[index].minX = min(bars[index].minX, frame.x)
                    bars[index].maxX = max(bars[index].maxX, frame.x + frame.width)
                    bars[index].members.append(position)
                }
            }
        }
        var joined = items
        for (number, bar) in bars.enumerated() where bar.members.count >= 2 {
            guard let box = try? ScreenRect(
                x: bar.minX,
                y: bar.minY,
                width: bar.maxX - bar.minX,
                height: bar.maxY - bar.minY
            ) else { continue }
            for position in bar.members {
                joined[position] = items[position].with(surface: number, coverFrame: box)
            }
        }
        return joined
    }

    /// The surface number of the joined system keyboard (tab bars number from zero).
    public static let keyboardSurface = -1

    /// One element as the keyboard identity reads it: structure and geometry only, never text.
    public struct KeyboardCandidate: Sendable, Hashable {
        /// Position of the parent in the same pre-order list.
        public let parent: Int?
        /// The platform's keyboard container (iOS `XCUIElementTypeKeyboard`/`AXKeyboard`, Android
        /// `*KeyboardView`): reserved to the system keyboard.
        public let isKeyboard: Bool
        /// A keyboard key (`XCUIElementTypeKey`/`AXKey`, or the `keyboardKey` trait).
        public let isKey: Bool
        public let isWindow: Bool
        /// A control iOS draws beside the keyboard, known by its system accessibility identifier
        /// (`shift`, `dictation`, …). Never by its label: the globe's "Next keyboard" is a word in
        /// the device's language.
        public let isKnownControl: Bool
        /// Where the element is drawn; nil when the source gave no frame.
        public let frame: ScreenRect?
        /// No label, identifier or value: nothing a person or the agent could name it by.
        public let isUnnamed: Bool

        public init(
            parent: Int?,
            isKeyboard: Bool,
            isKey: Bool,
            isWindow: Bool,
            isKnownControl: Bool,
            frame: ScreenRect? = nil,
            isUnnamed: Bool = false
        ) {
            self.parent = parent
            self.isKeyboard = isKeyboard
            self.isKey = isKey
            self.isWindow = isWindow
            self.isKnownControl = isKnownControl
            self.frame = frame
            self.isUnnamed = isUnnamed
        }
    }

    /// Every element of the system keyboard, by identity, never by counting one-letter buttons: a
    /// keypad the app draws itself is content. The keyboard container and its whole subtree, any
    /// loose key (the host accessibility source gives keys with the application as parent and no
    /// container), and, in a window holding the keyboard container, the row iOS draws beside it:
    /// a known control identifier, or anything drawn from the keyboard's top edge down (the globe
    /// and dictation row sit under the keys; the input accessory bar sits above and stays content).
    /// Relies on pre-order: a parent always comes before its children.
    ///
    /// `keyboardFrame` is the keyboard as another read of the platform identified it (iOS: the
    /// automation view's keyboard container, when this is the screen reader's tree, which hangs
    /// the keyboard's unnamed parts loose beside its keys): an unnamed element inside it is part
    /// of the keyboard.
    public static func keyboardMembers(
        _ candidates: [KeyboardCandidate],
        keyboardFrame: ScreenRect? = nil
    ) -> [Bool] {
        var members = [Bool](repeating: false, count: candidates.count)
        for (position, candidate) in candidates.enumerated() {
            let underKeyboard = candidate.parent.map { members.indices.contains($0) && members[$0] } ?? false
            members[position] = candidate.isKeyboard || candidate.isKey || underKeyboard
        }
        guard members.contains(true) else { return members }
        if let keyboardFrame {
            joinUnnamedParts(of: keyboardFrame, candidates, into: &members)
        }
        func window(of position: Int) -> Int? {
            var current = candidates[position].parent
            var steps = 0
            while let parent = current, candidates.indices.contains(parent), steps < candidates.count {
                if candidates[parent].isWindow { return parent }
                current = candidates[parent].parent
                steps += 1
            }
            return nil
        }
        // The top edge of the keyboard container in each window that holds one. A container with no
        // children (iOS 27 leaves an empty one where the keyboard is drawn, in the app's own
        // hierarchy) says nothing about its window: only a container that holds the keyboard does.
        let parents = Set(candidates.compactMap(\.parent))
        var keyboardTop: [Int: Double] = [:]
        var keyboardWindows: Set<Int> = []
        for position in candidates.indices where candidates[position].isKeyboard && parents.contains(position) {
            guard let host = window(of: position) else { continue }
            keyboardWindows.insert(host)
            if let frame = candidates[position].frame, !frame.isEmpty {
                keyboardTop[host] = min(keyboardTop[host] ?? .infinity, frame.y)
            }
        }
        guard !keyboardWindows.isEmpty else { return members }
        for position in candidates.indices where !members[position] && !candidates[position].isWindow {
            guard let host = window(of: position), keyboardWindows.contains(host) else { continue }
            let candidate = candidates[position]
            if candidate.isKnownControl {
                members[position] = true
            } else if let top = keyboardTop[host], let frame = candidate.frame, !frame.isEmpty, frame.y >= top {
                members[position] = true
            }
        }
        return members
    }

    /// The keyboard's unnamed parts the screen reader's tree hangs loose beside its keys (iOS 27.2
    /// assistive read: the three suggestion buttons right above the keys and
    /// the area under them, all with no name, under the application): an element with no label,
    /// identifier or value, with no children, whose frame lies inside the keyboard's frame (2 pt slack). The
    /// keyboard's frame comes from the platform's own identity of the keyboard, never from where
    /// the keys happen to be. A named element under the keyboard is the app's (a row the keyboard
    /// hides) and stays content, covered by the keyboard; so does a bar above it ("Done").
    static func joinUnnamedParts(
        of keyboardFrame: ScreenRect,
        _ candidates: [KeyboardCandidate],
        into members: inout [Bool]
    ) {
        guard !keyboardFrame.isEmpty else { return }
        let slack = 2.0
        // Only leaves: an unnamed app group under the keyboard (a toolbar) may hold named
        // controls, and a member hides its whole subtree from the lean tree.
        let parents = Set(candidates.compactMap(\.parent))
        for (position, candidate) in candidates.enumerated()
        where !members[position] && candidate.isUnnamed && !parents.contains(position) {
            guard let frame = candidate.frame, !frame.isEmpty,
                  frame.x >= keyboardFrame.x - slack,
                  frame.y >= keyboardFrame.y - slack,
                  frame.x + frame.width <= keyboardFrame.x + keyboardFrame.width + slack,
                  frame.y + frame.height <= keyboardFrame.y + keyboardFrame.height + slack
            else { continue }
            members[position] = true
        }
    }

    /// Joins the system keyboard into one surface: every member acts and covers with the box
    /// around the keyboard's frame and its drawn leaves (relies on pre-order and depth), and members never cover each other. A field under the keyboard is
    /// covered by "the keyboard", whichever key or suggestion sits on its point, and a gap between
    /// keys still lands on the keyboard.
    public static func joiningKeyboard(_ items: [Item], members: [Bool]) -> [Item] {
        guard members.count == items.count else { return items }
        var minX = Double.infinity, minY = Double.infinity
        var maxX = -Double.infinity, maxY = -Double.infinity
        // The box is the keyboard's own frame (a member whose parent is not one) and what is drawn
        // (leaves: keys, suggestions, the globe row). A group in between may report a frame far
        // past the keys (iOS 27's suggestion bar holds one 1244 pt high starting above the screen,
        // measured), which would cover everything.
        var ancestors: [(depth: Int, member: Bool)] = []
        var drawn = [Bool](repeating: false, count: items.count)
        for position in items.indices {
            let depth = items[position].depth
            while let last = ancestors.last, last.depth >= depth { ancestors.removeLast() }
            let parentIsMember = ancestors.last?.member ?? false
            let isLeaf = position + 1 == items.count || items[position + 1].depth <= depth
            drawn[position] = members[position] && (isLeaf || !parentIsMember)
            ancestors.append((depth, members[position]))
        }
        for position in items.indices where drawn[position] {
            guard let frame = items[position].frame, !frame.isEmpty else { continue }
            minX = min(minX, frame.x)
            minY = min(minY, frame.y)
            maxX = max(maxX, frame.x + frame.width)
            maxY = max(maxY, frame.y + frame.height)
        }
        guard minX < maxX, minY < maxY,
              let box = try? ScreenRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        else { return items }
        var joined = items
        for position in items.indices where members[position] {
            joined[position] = items[position].with(surface: keyboardSurface, coverFrame: box, acts: true)
        }
        return joined
    }

    // MARK: Bars of fixed chrome

    /// The largest share of the screen's height a bar takes (a large-title navigation bar is
    /// about 12%, a tab bar 10%; a section of a list is taller, or holds nothing of its own).
    static let barMaximumHeightFraction = 0.25
    /// The smallest share of the screen's width a bar spans.
    static let barMinimumWidthFraction = 0.5
    /// How close to the top or bottom edge a bar lies, as a share of the screen's height.
    static let barEdgeFraction = 0.2

    /// Marks the bars of fixed chrome: an element that does not act itself, lies as a band along
    /// the top or bottom edge of the screen (at most a quarter of its height, at least half its
    /// width, within a fifth of its height from the edge), holds a control in its own subtree
    /// (the title bar's buttons, the tab bar's tabs) and is not scrolled content: no container
    /// above it has children that run past the screen. Structure and geometry only, never text.
    ///
    /// What it fixes: the bar's background takes the touch across its whole frame, and that
    /// background is in no tree (the iOS 26 tab bar's glass, the navigation bar under its title).
    /// A row of a list (groups around its button) lies in such a container, and a section of
    /// a list on the iOS host tree holds no children (its rows are its siblings): neither is a bar.
    public static func markingBars(_ items: [Item], viewport: ScreenRect) -> [Item] {
        guard viewport.width > 0, viewport.height > 0 else { return items }
        let structure = Structure(items)
        var overflowingParents: Set<Int> = []
        for position in items.indices {
            guard let parent = structure.parent[position], let frame = items[position].frame,
                  !frame.isEmpty, runsPast(frame, viewport)
            else { continue }
            overflowingParents.insert(parent)
        }
        // Inside scrolled content at any depth: under a container whose children run past the
        // screen (a row's nested wrapper groups have one child each, so the parent alone is not
        // enough). Pre-order puts a parent before its children.
        var scrolled = [Bool](repeating: false, count: items.count)
        for position in items.indices {
            guard let parent = structure.parent[position] else { continue }
            scrolled[position] = scrolled[parent] || overflowingParents.contains(parent)
        }
        var marked = items
        for position in items.indices where !items[position].acts && !scrolled[position] {
            guard let frame = items[position].frame, isBand(frame, in: viewport) else { continue }
            let end = structure.subtreeEnd[position]
            guard end > position + 1, items[(position + 1) ..< end].contains(where: \.acts) else { continue }
            marked[position] = items[position].with(
                surface: items[position].surface,
                coverFrame: edgeFrame(of: frame, in: viewport),
                bar: true
            )
        }
        return marked
    }

    /// A bar covers through to its edge of the screen: the strip between a title bar and the top
    /// is the status bar (another process, in no app tree; a tap there scrolls the list to the
    /// top), the strip under a tab bar is the home indicator's. Measured on iOS 27.2:
    /// the title bar's frame starts at y 62 under a 62 pt status bar.
    static func edgeFrame(of frame: ScreenRect, in viewport: ScreenRect) -> ScreenRect {
        let top = frame.y + frame.height / 2 < viewport.y + viewport.height / 2
        let minY = top ? viewport.y : frame.y
        let maxY = top ? frame.y + frame.height : viewport.y + viewport.height
        return (try? ScreenRect(x: frame.x, y: minY, width: frame.width, height: max(0, maxY - minY))) ?? frame
    }

    static func isBand(_ frame: ScreenRect, in viewport: ScreenRect) -> Bool {
        guard !frame.isEmpty,
              frame.height <= viewport.height * barMaximumHeightFraction,
              frame.width >= viewport.width * barMinimumWidthFraction
        else { return false }
        let edge = viewport.height * barEdgeFraction
        return frame.y <= viewport.y + edge
            || frame.y + frame.height >= viewport.y + viewport.height - edge
    }

    /// A frame that crosses an edge of the screen (1 pt of slack): content larger than what shows.
    static func runsPast(_ frame: ScreenRect, _ viewport: ScreenRect) -> Bool {
        let slack = 1.0
        return frame.y < viewport.y - slack || frame.x < viewport.x - slack
            || frame.y + frame.height > viewport.y + viewport.height + slack
            || frame.x + frame.width > viewport.x + viewport.width + slack
    }

    /// Parent and subtree end of each item, from pre-order and depth.
    public struct Structure: Sendable {
        let parent: [Int?]
        /// One past the last item of each item's subtree.
        let subtreeEnd: [Int]

        public init(_ items: [Item]) {
            var parent = [Int?](repeating: nil, count: items.count)
            var end = [Int](repeating: items.count, count: items.count)
            var stack: [Int] = []
            for position in items.indices {
                while let last = stack.last, items[last].depth >= items[position].depth {
                    end[last] = position
                    stack.removeLast()
                }
                parent[position] = stack.last
                stack.append(position)
            }
            self.parent = parent
            subtreeEnd = end
        }

        /// `ancestor` holds `index` in its subtree (an item is not its own ancestor).
        public func isAncestor(_ ancestor: Int, of index: Int) -> Bool {
            ancestor < index && index < subtreeEnd[ancestor]
        }

        /// The child of `ancestor` on the path down to `index` (`index` itself when it is one).
        func branch(of index: Int, under ancestor: Int) -> Int? {
            var current = index
            while let up = parent[current] {
                if up == ancestor { return current }
                current = up
            }
            return nil
        }
    }

    private static func contains(_ outer: ScreenRect, _ inner: ScreenRect) -> Bool {
        let slack = 1.0
        return inner.x >= outer.x - slack && inner.y >= outer.y - slack
            && inner.x + inner.width <= outer.x + outer.width + slack
            && inner.y + inner.height <= outer.y + outer.height + slack
    }

    /// The tab surface held in a bar's subtree, when the bar is a tab bar's container.
    public static func surface(inSubtreeOf index: Int, in items: [Item], structure: Structure? = nil) -> Int? {
        guard items.indices.contains(index) else { return nil }
        let end = (structure ?? Structure(items)).subtreeEnd[index]
        return items[(index + 1) ..< end].lazy.compactMap(\.surface).first { $0 != keyboardSurface }
    }

    // MARK: Covering

    /// The point a touch on the element lands on: its activation point, or the centre of its frame.
    public static func touchPoint(of item: Item) -> (x: Double, y: Double)? {
        if let activation = item.activationPoint { return (activation.x, activation.y) }
        guard let frame = item.frame, !frame.isEmpty else { return nil }
        return (frame.x + frame.width / 2, frame.y + frame.height / 2)
    }

    /// The index of the first element drawn over `index` at its activation point, if any: a
    /// later element that acts or is a bar, outside the element's subtree; else a bar listed
    /// earlier whose parent holds the element too, in a branch that runs on past the bar's strip
    /// (the bar and the content drawn under it are siblings in one container, as a navigation
    /// stack lays them out), never one of the element's own ancestors. A branch that fits inside
    /// the bar's strip (a toast, a badge) is drawn on the bar, not under it. A bar's own control is never covered by content drawn
    /// under that bar.
    /// `structure` is `Structure(items)`, built once by a caller that asks for many elements.
    public static func coveringIndex(
        of index: Int,
        in items: [Item],
        structure: Structure? = nil,
        at activation: ScreenPoint? = nil
    ) -> Int? {
        guard items.indices.contains(index), items[index].frame != nil,
              let point = activation.map({ (x: $0.x, y: $0.y) }) ?? touchPoint(of: items[index])
        else { return nil }
        let element = items[index]
        func holds(_ candidate: Item) -> Bool {
            guard let box = candidate.coverFrame, !box.isEmpty,
                  candidate.surface == nil || candidate.surface != element.surface
            else { return false }
            return point.x >= box.x && point.x < box.x + box.width
                && point.y >= box.y && point.y < box.y + box.height
        }
        let structure = structure ?? Structure(items)
        /// `bar`, listed before `other`, is drawn over it: `other` lies in a sibling branch of the
        /// bar laid out under the whole bar.
        func isDrawn(_ bar: Int, over other: Int) -> Bool {
            guard bar < other, items[bar].bar, !structure.isAncestor(bar, of: other),
                  let parent = structure.parent[bar], structure.isAncestor(parent, of: other),
                  let barBox = items[bar].coverFrame,
                  let branch = structure.branch(of: other, under: parent),
                  let branchFrame = items[branch].frame
            else { return false }
            // Content runs on past the bar (a scroll view under it, or one cut right below it); a
            // branch that fits inside the bar's strip (a toast, a badge) is drawn on it instead.
            return !contains(barBox, branchFrame)
        }
        // The bar the element belongs to, when it is a bar's control: content scrolled under that
        // bar is drawn beneath it and cannot cover it, though the tree lists it later.
        var ownBar = structure.parent[index]
        while let current = ownBar, !items[current].bar { ownBar = structure.parent[current] }
        // Skip the element's own subtree: its content is the element.
        var later = structure.subtreeEnd[index]
        while later < items.count {
            let candidate = items[later]
            if candidate.acts || candidate.bar, holds(candidate),
               !(ownBar.map { isDrawn($0, over: later) } ?? false)
            {
                return later
            }
            later += 1
        }
        var earlier = index - 1
        while earlier >= 0 {
            if isDrawn(earlier, over: index), holds(items[earlier]) {
                return earlier
            }
            earlier -= 1
        }
        return nil
    }
}
