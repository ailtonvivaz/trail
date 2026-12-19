import SwiftUI
import TrailClient

/// What a person is about to do to Trail Microphone. Each one restarts Core Audio, which leaves
/// every simulator that was already open without sound until it restarts.
enum MicrophoneDriverChange: Hashable, Sendable {
    case install
    case update
    case remove

    /// The change that installs the driver in `status`: an outdated one is updated.
    static func installing(over status: MicrophoneDriverState.Status) -> Self {
        status == .outdated ? .update : .install
    }

    var action: MicrophoneDriverAction { self == .remove ? .remove : .install }

    var title: LocalizedStringResource {
        switch self {
        case .install: "microphone.driver.confirm.title.install"
        case .update: "microphone.driver.confirm.title.update"
        case .remove: "microphone.driver.confirm.title.remove"
        }
    }

    var plainButton: LocalizedStringResource {
        switch self {
        case .install: "microphone.driver.confirm.install"
        case .update: "microphone.driver.confirm.update"
        case .remove: "microphone.driver.confirm.remove"
        }
    }

    var restartButton: LocalizedStringResource {
        switch self {
        case .install: "microphone.driver.confirm.install_restart"
        case .update: "microphone.driver.confirm.update_restart"
        case .remove: "microphone.driver.confirm.remove_restart"
        }
    }

    var keepButton: LocalizedStringResource {
        switch self {
        case .install: "microphone.driver.confirm.install_keep"
        case .update: "microphone.driver.confirm.update_keep"
        case .remove: "microphone.driver.confirm.remove_keep"
        }
    }

    /// For logs.
    var logName: StaticString {
        switch self {
        case .install: "install"
        case .update: "update"
        case .remove: "remove"
        }
    }

    var role: ButtonRole? { self == .remove ? .destructive : nil }
}

/// The one confirmation before installing, updating or removing Trail Microphone, shared by the
/// Microphone tab and Settings. It names the simulators that are open and offers to restart them;
/// nothing restarts unasked.
private struct MicrophoneDriverConfirmation: ViewModifier {
    @Binding var change: MicrophoneDriverChange?
    /// The simulators that are open now.
    let simulators: [String]
    /// Runs the change; `true` restarts the simulators that lose sound.
    let perform: (MicrophoneDriverChange, Bool) -> Void

    func body(content: Content) -> some View {
        content.confirmationDialog(
            change.map { Text($0.title) } ?? Text(verbatim: ""),
            isPresented: Binding(get: { change != nil }, set: { if !$0 { change = nil } }),
            presenting: change
        ) { change in
            if simulators.isEmpty {
                Button(role: change.role) { perform(change, false) } label: { Text(change.plainButton) }
            } else {
                Button(role: change.role) { perform(change, true) } label: { Text(change.restartButton) }
                Button(role: change.role) { perform(change, false) } label: { Text(change.keepButton) }
            }
        } message: { _ in
            if simulators.isEmpty {
                Text("microphone.driver.confirm.message")
            } else {
                let names = simulators.formatted(.list(type: .and))
                if simulators.count == 1 {
                    Text("microphone.driver.confirm.message_simulators_one \(names)")
                } else {
                    Text("microphone.driver.confirm.message_simulators_other \(names)")
                }
            }
        }
    }
}

extension View {
    /// Presents the confirmation while `change` is set.
    func microphoneDriverConfirmation(
        _ change: Binding<MicrophoneDriverChange?>,
        simulators: [String],
        perform: @escaping (MicrophoneDriverChange, Bool) -> Void
    ) -> some View {
        modifier(MicrophoneDriverConfirmation(change: change, simulators: simulators, perform: perform))
    }
}
