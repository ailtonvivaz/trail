import SwiftUI

/// The glass capsule that takes a live list back to where its new entries arrive: the top of the
/// network list (newest first), the end of the logs (newest last, as in Xcode and Console). Shown
/// only while the person is scrolled away; with nothing new it names the edge, otherwise it counts
/// what arrived meanwhile.
struct ScrollJumpButton: View {
    enum Edge { case top, bottom }

    let edge: Edge
    let count: Int
    /// The edge's name, when nothing new arrived ("Top", "End").
    let edgeTitle: LocalizedStringResource
    /// The count, pluralized by the catalog ("3 new").
    let countTitle: (Int) -> LocalizedStringResource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label {
                Text(count == 0 ? edgeTitle : countTitle(count))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
            } icon: {
                Image(systemName: edge == .top ? "arrow.up" : "arrow.down")
            }
            .animation(.default, value: count)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .transition(.move(edge: edge == .top ? .top : .bottom).combined(with: .opacity))
    }
}
