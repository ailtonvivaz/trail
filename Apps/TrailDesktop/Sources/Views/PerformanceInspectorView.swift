import Charts
import SwiftUI

/// Xcode's Debug navigator, in the inspector: the process and its sampling on top, a gauge per
/// metric group with its live value and sparkline, and the selected group's chart, statistics
/// and details below it.
struct PerformanceInspectorView: View {
    @Bindable var controller: PerformanceController
    let applicationID: String?
    /// On a physical iPhone the frame rate is the whole device's, not the app's.
    var isPhysicalIPhone = false

    @State private var selectedGroup: PerformanceGroup = .cpu

    var body: some View {
        content
    }

    @ViewBuilder
    private var content: some View {
        if applicationID == nil {
            unavailableContent(
                title: "performance.requires_application",
                description: "performance.requires_application_description",
                systemImage: "app.dashed"
            )
        } else if hasObservedMetric {
            live
        } else {
            switch controller.presentationState {
            case .idle, .requiresApplication:
                unavailableContent(
                    title: "performance.requires_application",
                    description: "performance.requires_application_description",
                    systemImage: "app.dashed"
                )
            case .loading:
                ContentUnavailableView {
                    Label("performance.loading", systemImage: "gauge.with.dots.needle.33percent")
                } actions: {
                    ProgressView().controlSize(.small)
                }
            case let .unavailable(error):
                errorContent(title: "performance.capability_unavailable", error: error, systemImage: "nosign")
            case let .failed(error):
                errorContent(title: "performance.failed", error: error, systemImage: "exclamationmark.triangle")
            case .noData, .live, .paused, .retrying:
                unavailableContent(
                    title: "performance.no_data",
                    description: "performance.no_data_description",
                    systemImage: "chart.xyaxis.line"
                )
            }
        }
    }

    private var live: some View {
        let groups = observedGroups
        let group = groups.contains(selectedGroup) ? selectedGroup : groups.first ?? .cpu
        return Form {
            Section {
                if let applicationID {
                    LabeledContent("performance.process") {
                        if let processID = controller.latestSample?.selectedProcessID {
                            Text(verbatim: "\(applicationID) · \(processID)")
                        } else {
                            Text(verbatim: applicationID)
                        }
                    }
                    .lineLimit(1)
                }
                LabeledContent("performance.state") {
                    Label {
                        Text(statusTitle)
                    } icon: {
                        Image(systemName: statusSymbol)
                    }
                    .foregroundStyle(controller.presentationState == .live ? Color.green : Color.secondary)
                }
                contextualNotice
                HStack {
                    Button(
                        controller.isPaused ? "performance.resume" : "performance.pause",
                        systemImage: controller.isPaused ? "play.fill" : "pause.fill"
                    ) {
                        Task { await controller.togglePause() }
                    }
                    .accessibilityIdentifier("performance.pause-resume")
                    .disabled(!controller.canPause)
                    Spacer()
                    Button("performance.clear", systemImage: "trash", action: controller.clear)
                        .accessibilityIdentifier("performance.clear")
                        .disabled(controller.history.points.isEmpty)
                }
            }

            Section("performance.gauges") {
                ForEach(groups) { candidate in
                    PerformanceGaugeRow(
                        group: candidate,
                        points: controller.presentedPoints,
                        isSelected: candidate == group
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        selectedGroup = candidate
                        controller.endInspection()
                    }
                }
            }

            Section {
                PerformanceGroupChart(
                    group: group,
                    points: controller.presentedPoints,
                    selection: inspectionBinding,
                    endInspection: controller.endInspection
                )
                ForEach(group.metrics.filter { metric in
                    controller.presentedPoints.contains { $0.value(for: metric) != nil }
                }, id: \.self) { metric in
                    PerformanceStatistics(
                        metric: metric,
                        showsTitle: group.metrics.count > 1,
                        points: controller.presentedPoints,
                        inspectedValue: controller.inspectionDate == nil ? nil : controller.selectedPoint?.value(for: metric)
                    )
                }
            } header: {
                Text(group.title)
            } footer: {
                if isPhysicalIPhone, group == .frames {
                    Text("performance.frames.device_wide")
                }
            }

            PerformanceMetricsDetailView(
                group: group,
                details: selectedDetails,
                diagnosticNote: controller.latestSample?.diagnosticNote
            )
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var contextualNotice: some View {
        switch controller.presentationState {
        case let .retrying(attempt, error):
            Label {
                Text("performance.retrying \(attempt)") + Text(verbatim: " · ") + Text(error.localizationKey)
            } icon: {
                ProgressView().controlSize(.small)
            }
            .foregroundStyle(.secondary)
        case let .failed(error):
            Label {
                Text(error.localizationKey)
            } icon: {
                Image(systemName: "exclamationmark.triangle")
            }
            .foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }

    private var inspectionBinding: Binding<Date?> {
        Binding(
            get: { controller.inspectionDate },
            set: { controller.inspect(at: $0) }
        )
    }

    private var hasObservedMetric: Bool {
        controller.history.points.contains { point in
            DesktopPerformanceMetric.allCases.contains { point.value(for: $0) != nil }
                || point.details.hasObservation
        }
    }

    private var observedGroups: [PerformanceGroup] {
        PerformanceGroup.allCases.filter { group in
            group.metrics.contains { metric in
                controller.presentedPoints.contains { $0.value(for: metric) != nil }
            }
        }
    }

    private var selectedDetails: DesktopPerformanceDetails {
        controller.selectedPoint?.details
            ?? controller.latestSample?.details
            ?? DesktopPerformanceDetails()
    }

    private var statusTitle: LocalizedStringResource {
        switch controller.presentationState {
        case .idle: "performance.status.idle"
        case .requiresApplication: "performance.status.requires_application"
        case .loading: "performance.status.loading"
        case .live: "performance.status.live"
        case .paused: "performance.status.paused"
        case let .retrying(attempt, _): LocalizedStringResource("performance.retrying \(attempt)")
        case .noData: "performance.status.no_data"
        case .unavailable: "performance.status.unavailable"
        case .failed: "performance.status.failed"
        }
    }

    private var statusSymbol: String {
        switch controller.presentationState {
        case .live: "circle.fill"
        case .paused: "pause.circle.fill"
        case .loading, .retrying: "arrow.trianglehead.2.clockwise.rotate.90"
        case .failed, .unavailable: "exclamationmark.triangle.fill"
        case .idle, .requiresApplication, .noData: "circle.dashed"
        }
    }

    private func unavailableContent(
        title: LocalizedStringResource,
        description: LocalizedStringResource,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            Text(description)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func errorContent(
        title: LocalizedStringResource,
        error: PresentationError,
        systemImage: String
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
            }
        } description: {
            Text(error.localizationKey)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The gauges, in Xcode's order; the first metric is the headline value.
enum PerformanceGroup: CaseIterable, Identifiable, Hashable {
    case cpu, memory, disk, network, frames

    var id: Self { self }

    var title: LocalizedStringResource {
        switch self {
        case .cpu: "performance.group.cpu"
        case .memory: "performance.group.memory"
        case .disk: "performance.group.disk"
        case .network: "performance.group.network"
        case .frames: "performance.group.frames"
        }
    }

    var systemImage: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .disk: "internaldrive"
        case .network: "arrow.up.arrow.down"
        case .frames: "rectangle.on.rectangle"
        }
    }

    var metrics: [DesktopPerformanceMetric] {
        switch self {
        case .cpu: [.cpu]
        case .memory: [.memory]
        case .disk: [.diskReadRate, .diskWriteRate]
        case .network: [.networkReceiveRate, .networkSendRate]
        case .frames: [.jank, .frameP95]
        }
    }
}

private struct PerformanceGaugeRow: View {
    let group: PerformanceGroup
    let points: [DesktopPerformancePoint]
    let isSelected: Bool

    private var headline: DesktopPerformanceMetric { group.metrics[0] }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: group.systemImage)
                .frame(width: 20)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(group.title).fontWeight(isSelected ? .semibold : .regular)
                PerformanceMetricValue(value: points.last(where: { $0.value(for: headline) != nil })?.value(for: headline), metric: headline)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Chart(DesktopPerformanceHistory.chartPoints(points: points, metric: headline)) { point in
                LineMark(
                    x: .value("performance.time", point.capturedAt),
                    y: .value(group.title, point.value),
                    series: .value("performance.segment", point.segment)
                )
                .interpolationMethod(.monotone)
                .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartYScale(domain: .automatic(includesZero: true))
            .frame(width: 110, height: 28)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(isSelected ? 90 : 0))
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct PerformanceGroupChart: View {
    let group: PerformanceGroup
    let points: [DesktopPerformancePoint]
    let selection: Binding<Date?>
    let endInspection: () -> Void

    var body: some View {
        Chart {
            ForEach(group.metrics, id: \.self) { metric in
                let name = String(localized: metric.localizedTitle)
                ForEach(DesktopPerformanceHistory.chartPoints(points: points, metric: metric)) { point in
                    LineMark(
                        x: .value("performance.time", point.capturedAt),
                        y: .value(name, point.value),
                        series: .value("performance.segment", "\(name)-\(point.segment)")
                    )
                    .foregroundStyle(by: .value("performance.series", name))
                    .interpolationMethod(.monotone)
                }
            }
            if let date = selection.wrappedValue {
                RuleMark(x: .value("performance.inspected_time", date))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .chartXSelection(value: selection)
        .chartLegend(group.metrics.count > 1 ? .visible : .hidden)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                AxisGridLine()
                AxisValueLabel(format: .dateTime.minute().second())
            }
        }
        .chartYAxis {
            AxisMarks(position: .trailing) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let number = value.as(Double.self) { group.metrics[0].axisText(number) }
                }
            }
        }
        .chartYScale(domain: .automatic(includesZero: true))
        .frame(height: 150)
        .padding(.vertical, 4)
        .onHover { hovering in
            if !hovering { endInspection() }
        }
        .accessibilityLabel(Text(group.title))
    }
}

private struct PerformanceStatistics: View {
    let metric: DesktopPerformanceMetric
    let showsTitle: Bool
    let points: [DesktopPerformancePoint]
    let inspectedValue: Double?

    var body: some View {
        let statistics = DesktopPerformanceStatistics(values: points.map { $0.value(for: metric) })
        VStack(alignment: .leading, spacing: 4) {
            if showsTitle {
                Text(metric.localizedTitle).font(.subheadline.weight(.medium))
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 2) {
                GridRow {
                    Text(inspectedValue == nil ? "performance.current" : "performance.selected")
                    Text("performance.minimum")
                    Text("performance.average")
                    Text("performance.maximum")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                GridRow {
                    PerformanceMetricValue(value: inspectedValue ?? statistics.current, metric: metric)
                    PerformanceMetricValue(value: statistics.minimum, metric: metric)
                    PerformanceMetricValue(value: statistics.average, metric: metric)
                    PerformanceMetricValue(value: statistics.maximum, metric: metric)
                }
                .font(.callout)
                .monospacedDigit()
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}

private struct PerformanceMetricValue: View {
    let value: Double?
    let metric: DesktopPerformanceMetric

    var body: some View {
        if let value {
            metric.formattedText(value)
        } else {
            Text("performance.value_unavailable")
                .foregroundStyle(.secondary)
        }
    }
}

extension DesktopPerformanceMetric {
    var localizedTitle: LocalizedStringResource {
        switch self {
        case .cpu: "performance.cpu"
        case .memory: "performance.memory"
        case .jank: "performance.frames.jank"
        case .frameP95: "performance.frames.p95"
        case .diskReadRate: "performance.disk.read_rate"
        case .diskWriteRate: "performance.disk.write_rate"
        case .networkReceiveRate: "performance.network.receive_rate"
        case .networkSendRate: "performance.network.send_rate"
        }
    }

    func axisText(_ value: Double) -> Text {
        switch self {
        case .cpu, .jank:
            Text(value / 100, format: .percent.precision(.significantDigits(1...2)))
        case .frameP95:
            Text(value, format: .number.precision(.significantDigits(1...3)))
        case .memory, .diskReadRate, .diskWriteRate, .networkReceiveRate, .networkSendRate:
            Text(Int64(value.rounded()), format: .byteCount(style: .memory, spellsOutZero: false))
        }
    }

    func formattedText(_ value: Double) -> Text {
        switch self {
        case .cpu, .jank:
            Text(value / 100, format: .percent.precision(.fractionLength(0...1)))
        case .memory:
            Text(Int64(value.rounded()), format: .byteCount(style: .memory))
        case .frameP95:
            Text(value, format: .number.precision(.fractionLength(0...2)))
                + Text("performance.unit.milliseconds_suffix")
        case .diskReadRate, .diskWriteRate, .networkReceiveRate, .networkSendRate:
            Text(Int64(value.rounded()), format: .byteCount(style: .memory))
                + Text("performance.unit.per_second_suffix")
        }
    }
}
