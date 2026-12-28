import SwiftUI
import TrailAppUI

/// The provider's snapshot is the source for both the outline and the canvas marks.
/// System accessibility settings and screen-reader controls need separate capabilities.
struct InstanceElementsView: View {
    @Bindable var controller: PerceptionController
    let applicationID: String

    var body: some View {
        VStack(spacing: 0) {
            if let error = controller.lastError {
                VStack(spacing: 8) {
                    Text(error.localizationKey).foregroundStyle(.secondary)
                    NoticeErrorDetails(error: error)
                    Button("action.retry") { Task { await controller.refreshNow() } }
                }
                .padding()
            }
            VSplitView {
                tree.frame(minHeight: 110)
                if let element = controller.selectedElement {
                    details(element)
                        .frame(minHeight: 96, idealHeight: 200, maxHeight: 320)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                FilterSearchField(prompt: "accessibility.elements.search", text: $controller.query)
                Toggle(isOn: $controller.overlaysVisible) {
                    Label("instance.elements.frames", systemImage: "rectangle.dashed")
                }
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .help(Text("instance.elements.frames"))
            }
            .padding(10)
        }
        .onAppear { controller.inspectInstance(applicationID) }
        .onDisappear { controller.inspectInstance(nil) }
    }

    @ViewBuilder private var tree: some View {
        if controller.snapshot == nil {
            if controller.lastError == nil {
                ProgressView("accessibility.elements.loading")
                    .controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if controller.filteredTree.isEmpty {
            if controller.query.isEmpty {
                ContentUnavailableView("accessibility.elements.empty", systemImage: "list.bullet.indent")
            } else {
                ContentUnavailableView.search(text: controller.query)
            }
        } else {
            PerceptionOutlineView(
                roots: controller.filteredTree,
                selectionStableID: controller.selectedElement?.stableID,
                revealContext: controller.query,
                selection: Binding(get: { controller.selectedElementID }, set: controller.select(elementID:))
            )
        }
    }

    private func details(_ element: DesktopPerceptionElement) -> some View {
        Form {
            LabeledContent("accessibility.element.role", value: element.role)
            if let id = element.accessibilityIdentifier {
                LabeledContent("accessibility.element.identifier", value: id)
            }
            if let label = element.label ?? element.title {
                LabeledContent("accessibility.element.label", value: label)
            }
            if let value = element.value {
                LabeledContent("accessibility.element.value", value: value)
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }
}
