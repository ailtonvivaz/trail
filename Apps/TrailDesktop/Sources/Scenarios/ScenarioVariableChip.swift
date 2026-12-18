import SwiftUI
import TrailAppUI
import TrailClient

/// What the window knows of a Scenario's variables: which are secret, and the value each runs with.
struct ScenarioVariableValues {
    var variables: [TrailScenarioVariable] = []
    var value: (TrailScenarioVariable) -> String? = { _ in nil }

    func variable(_ name: String) -> TrailScenarioVariable? { variables.first { $0.name == name } }
}

/// A value of a step that names variables: the text as written, each variable as a chip with its
/// name. The help tag says the value it runs with; a secret one shows a lock and never its value.
struct ScenarioValueWithVariables: View {
    let template: String
    let values: ScenarioVariableValues

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(ScenarioVariableText.parts(template).enumerated()), id: \.offset) { _, part in
                switch part {
                case let .text(text): Text(verbatim: text)
                case let .variable(name): ScenarioVariableChip(name: name, values: values)
                }
            }
        }
        .lineLimit(1)
    }
}

struct ScenarioVariableChip: View {
    let name: String
    let values: ScenarioVariableValues

    var body: some View {
        let variable = values.variable(name)
        let secret = variable?.secret ?? false
        HStack(spacing: 3) {
            if secret { Image(systemName: "lock.fill").imageScale(.small).accessibilityHidden(true) }
            Text(verbatim: name)
        }
        .fontWeight(.medium)
        .foregroundStyle(.tint)
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(.tint.opacity(0.15), in: .rect(cornerRadius: 5))
        .help(help(variable, secret: secret))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("scenario.value.variable \(name)"))
    }

    private func help(_ variable: TrailScenarioVariable?, secret: Bool) -> Text {
        if secret { return Text("scenario.value.secret") }
        guard let variable, let value = values.value(variable), !value.isEmpty else { return Text("scenario.value.empty") }
        return Text(verbatim: value)
    }
}
