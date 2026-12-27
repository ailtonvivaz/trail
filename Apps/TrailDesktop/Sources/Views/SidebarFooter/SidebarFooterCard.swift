import SwiftUI
import TrailMirror

/// The offer card (layout Label): icon + title on one line; description and actions below, at the
/// card's edge. Nothing has a fixed height: row and card follow their content and grow with the text
/// size. Fill is `controlBackgroundColor` (opaque: nothing of the sidebar shows through while cards
/// overlap), radius 10, no shadow; the deck tones the levels behind on top of it.
struct SidebarFooterCard: View {
    var item: SidebarFooterItem
    var dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(item.title).font(.subheadline.weight(.semibold))
            } icon: {
                Image(symbol: item.symbol).foregroundStyle(item.tint).accessibilityHidden(true)
            }
            .padding(.trailing, item.dismissible ? 18 : 0)
            detail
            actions.padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .overlay(alignment: .topTrailing) {
            if item.dismissible {
                Button(action: dismiss) {
                    Label("action.dismiss", systemImage: "xmark").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .controlSize(.small)
                .help(Text("action.dismiss"))
                .padding(10)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor))
        }
    }

    private var detailStyle: AnyShapeStyle {
        item.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)
    }

    private var detail: some View {
        item.detail
            .font(.caption)
            .foregroundStyle(detailStyle)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View {
        HStack(spacing: 10) {
            // Every variant stays in the layout; only the active one shows (no height jump).
            ZStack(alignment: .leading) {
                HStack(spacing: 10) {
                    if let primary = item.primary {
                        Button(primary.title) { primary.run() }
                            .disabled(primary.disabled)
                    }
                    if let secondary = item.secondary {
                        Button(secondary.title) { secondary.run() }
                    }
                }
                .opacity(item.isRunning ? 0 : 1)
                .accessibilityHidden(item.isRunning)
                .allowsHitTesting(!item.isRunning)
                if let cancel = item.cancel {
                    Button("action.cancel") { cancel() }
                        .opacity(item.isRunning ? 1 : 0)
                        .accessibilityHidden(!item.isRunning)
                        .allowsHitTesting(item.isRunning)
                }
            }
            Spacer(minLength: 0)
            // Offers never run a job: no progress slot, so the action row is as tall as its text.
            if !item.dismissible {
                progressIndicator
                    .opacity(item.isRunning ? 1 : 0)
                    .accessibilityHidden(!item.isRunning)
            }
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .tint(.accentColor)
        .animation(.easeInOut(duration: 0.2), value: item.isRunning)
    }

    /// Small circular progress; indeterminate while idle so the slot keeps its size.
    @ViewBuilder private var progressIndicator: some View {
        switch item.progress {
        case let .determinate(value):
            ProgressView(value: value).progressViewStyle(.circular).controlSize(.small)
                .animation(.smooth, value: value)
        case .none, .indeterminate:
            ProgressView().progressViewStyle(.circular).controlSize(.small)
        }
    }
}
