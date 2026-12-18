import AppKit
import SwiftUI
import TrailAppUI
import TrailClient

/// A step in the Scenario's window: what it does, how it went, and, opened in place, what the sentence
/// leaves out. Nothing more to show, no chevron. Copy Step is in the row's context menu.
struct ScenarioStepRow: View {
    let step: ScenarioStepItem
    var values = ScenarioVariableValues()
    @Binding var isExpanded: Bool

    private var expandable: Bool { !step.wording.parameters.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ScenarioStepMark(index: step.id, verdict: step.verdict).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    if let title = step.title {
                        Text(verbatim: title)
                        step.wording.sentence.font(.caption).foregroundStyle(.secondary).textRenderer(ScenarioVariableChips())
                    } else {
                        step.wording.sentence.textRenderer(ScenarioVariableChips())
                    }
                    if step.verdict == "failed", let run = step.run { failure(run) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let milliseconds = step.run?.durationMilliseconds {
                    Text(
                        Duration.milliseconds(milliseconds),
                        format: .units(allowed: [.seconds], width: .narrow, fractionalPart: .show(length: 1))
                    )
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                // Down, not right: it opens in place; a trailing right chevron goes to another page.
                // Every row keeps its place, so the durations line up.
                Image(systemName: "chevron.down")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isExpanded ? -180 : 0))
                    .opacity(expandable ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .contentShape(.rect)
            .onTapGesture {
                guard expandable else { return }
                withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(expandable ? .isButton : [])
            .accessibilityAction {
                if expandable { isExpanded.toggle() }
            }
            if expandable, isExpanded { details }
        }
        .opacity(step.verdict == "skipped" ? 0.5 : 1)
        .help(step.line.map { Text("scenario.line \($0)") } ?? Text(verbatim: ""))
        .contextMenu { copyButton }
    }

    private func failure(_ run: TrailScenarioRun.Step) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(ScenarioFailureWording.step(run))
            if let line = step.line { Text("scenario.line \(line)").foregroundStyle(.secondary) }
        }
        .font(.callout)
        .padding(.top, 2)
        .help(Text(verbatim: run.message ?? ""))
    }

    private var details: some View {
        HStack(alignment: .top, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(step.wording.parameters) { parameter in
                    GridRow {
                        parameter.label.foregroundStyle(.secondary)
                        if let template = parameter.template {
                            ScenarioValueWithVariables(template: template, values: values)
                        } else {
                            parameter.value.textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(10)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        .padding(.leading, 26)
    }

    /// The step as the file has it, to hand to whoever edits the file.
    @ViewBuilder
    private var copyButton: some View {
        if let source = step.source, !source.isEmpty {
            Button("scenario.copy_step", systemImage: "document.on.document") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(source, forType: .string)
            }
        }
    }
}
