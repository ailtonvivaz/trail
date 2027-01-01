import SwiftUI
import TrailAppUI
import UIKit

/// The same two groups for comparing a link and entering a nearby code. The cells are
/// decorative when editing. The single text field above them owns the actual selection.
struct PairingCode: View {
    let code: String
    var selection: NSRange?
    var fontSize: CGFloat = 34

    private static func cellWidth(_ size: CGFloat) -> CGFloat { max(44, size + 10) }
    static func width(_ size: CGFloat) -> CGFloat { 6 * cellWidth(size) + 4 * 8 + 16 }
    static func height(_ size: CGFloat) -> CGFloat { max(58, size * 1.5) }

    var body: some View {
        HStack(spacing: 16) {
            group(0..<3)
            group(3..<6)
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: code.map(String.init).joined(separator: " ")))
    }

    private func group(_ indices: Range<Int>) -> some View {
        let digits = Array(code)
        return HStack(spacing: 8) {
            ForEach(indices, id: \.self) { index in
                let filled = index < digits.count
                let selected = selection?.contains(index) == true
                let cursor = selection?.length == 0 && selection?.location == index
                let cell = RoundedRectangle(cornerRadius: 12)
                Text(verbatim: filled ? String(digits[index]) : "")
                    .font(.system(size: fontSize, weight: .semibold, design: .rounded).monospacedDigit())
                    .frame(width: Self.cellWidth(fontSize), height: Self.height(fontSize))
                    .background {
                        if selected { cell.fill(.selection) }
                    }
                    .background(Color(.secondarySystemGroupedBackground), in: cell)
                    .overlay {
                        if cursor || selected { cell.stroke(.tint, lineWidth: 2) }
                        if cursor {
                            Capsule().fill(.tint)
                                .frame(width: 2, height: fontSize - 2)
                                .offset(x: filled ? -fontSize / 2 + 1 : 0)
                        }
                    }
            }
        }
    }
}

struct NearbyPairingCodeField: View {
    @Binding var text: String
    let enabled: Bool
    let onInvalid: () -> Void
    let onSubmit: () -> Void

    @State private var selection: NSRange?
    @ScaledMetric(relativeTo: .largeTitle) private var fontSize: CGFloat = 34

    var body: some View {
        GeometryReader { proxy in
            let width = PairingCode.width(fontSize)
            let grouped = proxy.size.width >= width
            ZStack {
                if grouped {
                    PairingCode(code: text, selection: enabled ? selection : nil, fontSize: fontSize)
                        .accessibilityHidden(true)
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(.secondarySystemGroupedBackground))
                        .overlay {
                            if enabled, selection != nil {
                                RoundedRectangle(cornerRadius: 12).stroke(.tint, lineWidth: 2)
                            }
                        }
                }
                Editor(
                    text: $text, selection: $selection, grouped: grouped, fontSize: fontSize,
                    enabled: enabled, onInvalid: onInvalid, onSubmit: onSubmit
                )
                .padding(.horizontal, grouped ? 0 : 12)
            }
            .frame(width: grouped ? width : proxy.size.width, height: proxy.size.height)
            .frame(maxWidth: .infinity)
        }
        .frame(height: PairingCode.height(fontSize))
        .environment(\.layoutDirection, .leftToRight)
        .privacySensitive()
    }
}

private struct Editor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange?
    let grouped: Bool
    let fontSize: CGFloat
    let enabled: Bool
    let onInvalid: () -> Void
    let onSubmit: () -> Void

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.delegate = field
        field.keyboardType = .numberPad
        field.semanticContentAttribute = .forceLeftToRight
        field.textAlignment = .left
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.inlinePredictionType = .no
        field.writingToolsBehavior = .none
        field.textDragInteraction?.isEnabled = false
        if let drop = field.textDropInteraction { drop.view?.removeInteraction(drop) }
        field.accessibilityLabel = String(localized: "pairing.nearby.field.label")
        field.accessibilityHint = String(localized: "pairing.nearby.field.hint")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateUIView(_ field: Field, context: Context) {
        let refocus = enabled && !field.isEnabled
        field.editor = self
        field.isEnabled = enabled
        field.font = .monospacedDigitSystemFont(ofSize: fontSize, weight: .semibold)
        field.textColor = grouped ? .clear : .label
        field.tintColor = grouped ? .clear : nil
        if field.text != text { field.text = text }
        field.accessibilityValue = String(
            localized: "pairing.nearby.field.progress \(text.count) \(NearbyPairingCodeInput.length)"
        )
        if refocus { field.focus() }
    }

    static func dismantleUIView(_ field: Field, coordinator: ()) {
        field.editor = nil
        field.resignFirstResponder()
        field.text = nil
    }

    final class Field: UITextField, UITextFieldDelegate {
        var editor: Editor?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { focus() }
        }

        func focus() {
            Task { @MainActor [weak self] in
                guard let self, window != nil, editor?.enabled == true, becomeFirstResponder() else { return }
                updateSelection()
            }
        }

        override func closestPosition(to point: CGPoint) -> UITextPosition? {
            guard editor?.grouped == true, bounds.width > 0, point.x.isFinite else {
                return super.closestPosition(to: point)
            }
            let fraction = min(1, max(0, point.x / bounds.width))
            let index = min(Int(fraction * CGFloat(NearbyPairingCodeInput.length)), text?.count ?? 0)
            return position(from: beginningOfDocument, offset: index)
        }

        func textFieldDidChangeSelection(_ textField: UITextField) { updateSelection() }
        func textFieldDidBeginEditing(_ textField: UITextField) { updateSelection() }
        func textFieldDidEndEditing(_ textField: UITextField) { updateSelection() }

        private func updateSelection() {
            // UIKit can move the selection during a SwiftUI update, e.g. when clearing an error.
            Task { @MainActor [weak self] in
                guard let self, let editor else { return }
                guard isFirstResponder, let selectedTextRange else {
                    editor.selection = nil
                    return
                }
                editor.selection = NSRange(
                    location: offset(from: beginningOfDocument, to: selectedTextRange.start),
                    length: offset(from: selectedTextRange.start, to: selectedTextRange.end)
                )
            }
        }

        func textField(
            _ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String
        ) -> Bool {
            apply(NearbyPairingCodeInput.edit(text ?? "", range: range, replacement: string))
            return false
        }

        /// Only the system's Paste action reads the clipboard. A one-digit paste is still a
        /// paste, so it must not be interpreted as a keystroke.
        override func paste(_ sender: Any?) {
            guard isFirstResponder, isEnabled else { return }
            apply(UIPasteboard.general.string.flatMap(NearbyPairingCodeInput.paste))
        }

        override func pasteAndMatchStyle(_ sender: Any?) { paste(sender) }

        private func apply(_ edit: NearbyPairingCodeInput?) {
            guard let editor, editor.enabled else { return }
            guard let edit else {
                editor.onInvalid()
                return
            }
            text = edit.text
            if let cursor = position(from: beginningOfDocument, offset: edit.cursor) {
                selectedTextRange = textRange(from: cursor, to: cursor)
            }
            editor.text = edit.text
            updateSelection()
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            if let editor, editor.enabled, editor.text.count == NearbyPairingCodeInput.length {
                editor.onSubmit()
            }
            return false
        }
    }
}
