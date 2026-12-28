import AppKit
import SwiftUI
import TrailAppUI
import TrailClient
import TrailMirror

struct InstanceGrid: View {
    let state: DesktopAppState
    let board: InstanceBoard
    let promoted: UUID?
    @State private var pinch: Double?

    var body: some View {
        GeometryReader { space in
            let gap: CGFloat = 14
            let minimum = board.height * 0.8 + 24
            let columns = max(1, Int((space.size.width - 40 + gap) / (minimum + gap)))
            let width = max(1, (space.size.width - 40 - CGFloat(columns - 1) * gap) / CGFloat(columns))
            let visible = board.shown
            let rowCount = (visible.count + columns - 1) / columns
            ScrollViewReader { proxy in
                ScrollView {
                    // Row-local transitions keep a wrapping card from crossing other apps.
                    LazyVStack(alignment: .leading, spacing: gap) {
                        ForEach(0..<rowCount, id: \.self) { row in
                            let batch = visible.dropFirst(row * columns).prefix(columns)
                            HStack(spacing: gap) {
                                ForEach(batch) { item in
                                    InstancePanel(state: state, board: board, item: item, promoted: promoted)
                                        .frame(width: width, height: board.height + 60)
                                        .transition(InstanceMotion.card)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(row)
                            .transition(InstanceMotion.card)
                        }
                    }
                    .animation(InstanceMotion.reflow, value: visible.map(\.id))
                    .padding(20)
                }
                .onChange(of: board.lastBatch) { _, batch in
                    guard let offset = visible.firstIndex(where: { batch.contains($0.id) }) else { return }
                    withAnimation(InstanceMotion.reflow) { proxy.scrollTo(offset / columns) }
                }
                .onAppear {
                    if let id = board.focused ?? board.selection.first,
                       let index = visible.firstIndex(where: { $0.id == id }) {
                        proxy.scrollTo(index / columns)
                    }
                }
                .onChange(of: columns) { _, count in
                    if let id = promoted ?? board.selection.first,
                       let index = visible.firstIndex(where: { $0.id == id }) {
                        proxy.scrollTo(index / count)
                    }
                }
                .onChange(of: board.applications) {
                    if !visible.isEmpty { withAnimation(InstanceMotion.reflow) { proxy.scrollTo(0, anchor: .top) } }
                }
                .onChange(of: board.platform) {
                    if !visible.isEmpty { withAnimation(InstanceMotion.reflow) { proxy.scrollTo(0, anchor: .top) } }
                }
                .simultaneousGesture(
                    MagnifyGesture().onChanged { event in
                        if pinch == nil { pinch = board.height }
                        board.height = min(520, max(215, (pinch ?? 304) * event.magnification))
                    }.onEnded { _ in pinch = nil }
                )
            }
        }
        .safeAreaInset(edge: .bottom) {
            if board.selection.count > 1 {
                InstanceSelectionTools(state: state, board: board)
                    .fixedSize()
                    .padding(.bottom, 12)
            }
        }
        .animation(InstanceMotion.short, value: board.selection.count > 1)
    }
}

private struct InstancePanel: View {
    let state: DesktopAppState
    let board: InstanceBoard
    let item: InstanceCard
    let promoted: UUID?
    @Environment(InspectorNavigation.self) private var navigation
    @State private var hover = false

    private var owner: DeviceWorkspaceController? {
        item.deviceID.flatMap(state.liveWorkspace)
    }

    private var isDiscarding: Bool {
        item.isDiscarding || item.deviceID.map(state.deletingDeviceIDs.contains) == true
    }

    var body: some View {
        let selected = board.selection.contains(item.id)
        let title = state.builds.title(for: item)
        VStack(spacing: 0) {
            header(title)
            GeometryReader { proxy in
                if item.canExpand, !isDiscarding, let owner, owner.showsLiveScreen {
                    let size = InstanceScreenLayout(geometry: owner.geometry, turns: owner.bareScreenTurns).size(in: proxy.size)
                    InstanceSurface(state: state, item: item, owner: owner, size: size, active: promoted == nil)
                        .anchorPreference(key: InstanceSlots.self, value: .bounds) { [item.id: $0] }
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }
                if isDiscarding || !item.canExpand || owner?.stream.hasPresentedFrame != true ||
                    owner?.showsLiveScreen != true || owner?.canvasMirrorIsDown == true {
                    InstanceProgress(state: state, item: item, owner: owner)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .transition(.opacity)
                }
            }
            .frame(height: board.height)
            .padding(.horizontal, 12)
            .animation(InstanceMotion.short, value: owner?.stream.hasPresentedFrame)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            RoundedRectangle(cornerRadius: 12).fill(.quinary)
                .contentShape(.rect)
                .onTapGesture { state.selectInstance(item, flags: NSEvent.modifierFlags) }
        }
        .background(Color.primary.opacity(hover ? 0.024 : 0), in: .rect(cornerRadius: 12))
        .onHover { hover = $0 }
        .animation(InstanceMotion.short, value: hover)
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.separator), lineWidth: selected ? 2 : 1)
                .allowsHitTesting(false)
        }
        .animation(InstanceMotion.short, value: selected)
        .animation(InstanceMotion.short, value: owner?.presence.controllingAgent)
        .opacity(isDiscarding ? 0.65 : 1)
        .allowsHitTesting(!isDiscarding)
        .animation(InstanceMotion.short, value: isDiscarding)
        .contentShape(.rect)
        .contextMenu { InstanceMenu(state: state, item: item, navigation: navigation) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .task(id: item.deviceID) {
            if let id = item.deviceID, !isDiscarding { state.showInstance(id) }
        }
        .onChange(of: owner?.presentedError) { _, error in
            if let error {
                state.presentedError = error
                owner?.presentedError = nil
            }
        }
    }

    private func header(_ title: String) -> some View {
        HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.headline).lineLimit(1).truncationMode(.middle)
                InstanceControlStatus(state: state, item: item, workspace: owner)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .onTapGesture(count: 2) { if item.canExpand { state.expandInstance(item) } }
            .onTapGesture { state.selectInstance(item, flags: NSEvent.modifierFlags) }
            HStack(spacing: 0) {
                if let owner, let driver = owner.presence.controllingAgent {
                    InstanceTakeOver(workspace: owner, agent: driver).transition(.opacity)
                }
                if item.canExpand {
                    Button { state.expandInstance(item) } label: {
                        Image(symbol: "trail.full-screen").frame(width: 26, height: 26).contentShape(.circle)
                    }
                    .buttonStyle(ControlPillButtonStyle(side: 26))
                    .accessibilityLabel(Text("instance.expand_named \(title)"))
                    .help(Text("instance.expand"))
                }
                if !isDiscarding {
                    Menu {
                        InstanceMenu(state: state, item: item, navigation: navigation)
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 26, height: 26).contentShape(.circle)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(ControlPillButtonStyle(side: 26))
                    .accessibilityLabel(Text("instance.actions \(title)"))
                    .help(Text("instance.actions \(title)"))
                }
            }
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        .frame(height: 48)
        .padding(.leading, 12)
        .padding(.trailing, 8)
    }
}
