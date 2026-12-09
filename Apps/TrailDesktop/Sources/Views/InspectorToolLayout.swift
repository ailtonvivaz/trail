import SwiftUI

/// A tool's frame inside the inspector. The tab strip above already names the tool, so the title
/// is only its accessibility label; a tool with actions gets a slim bar for them.
struct InspectorToolLayout<Actions: View, Content: View>: View {
    let title: LocalizedStringResource
    private let actions: Actions
    private let content: Content

    init(
        title: LocalizedStringResource,
        @ViewBuilder actions: () -> Actions,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.actions = actions()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            if Actions.self != EmptyView.self {
                HStack(spacing: 8) {
                    Spacer(minLength: 8)
                    actions
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider()
            }

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
    }
}

extension InspectorToolLayout where Actions == EmptyView {
    init(
        title: LocalizedStringResource,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.actions = EmptyView()
        self.content = content()
    }
}
