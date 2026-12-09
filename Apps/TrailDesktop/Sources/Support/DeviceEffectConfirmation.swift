import SwiftUI
import TrailClient

/// An effect the daemon refuses on a physical device until the call carries the person's confirmation.
/// A click in the Desktop already is that consent, so the Desktop sends the confirmation itself; only an
/// effect that erases data asks again first. Those two are the only ones with text, the Desktop's own and
/// never the daemon's English `summary`. The wire value is `ConfirmableEffect.rawValue`.
enum DeviceEffect: Hashable, Sendable {
    case applicationUninstall
    case applicationReset
    /// Any effect that can be undone: confirmed without asking, so it has no text.
    case other

    init(wire: String) {
        self = switch wire {
        case "application.uninstall": .applicationUninstall
        case "application.reset": .applicationReset
        default: .other
        }
    }

    /// Only for the destructive effects, the ones whose dialog still opens.
    var title: LocalizedStringResource {
        switch self {
        case .applicationUninstall: "device_effect.application_uninstall.title"
        case .applicationReset: "device_effect.application_reset.title"
        case .other: ""
        }
    }

    /// What is erased and that it cannot be restored.
    var message: LocalizedStringResource {
        switch self {
        case .applicationUninstall: "device_effect.application_uninstall.message"
        case .applicationReset: "device_effect.application_reset.message"
        case .other: ""
        }
    }

    var confirmTitle: LocalizedStringResource {
        switch self {
        case .applicationUninstall: "device_effect.application_uninstall.confirm"
        case .applicationReset: "device_effect.application_reset.confirm"
        case .other: ""
        }
    }

    var isDestructive: Bool {
        self == .applicationUninstall || self == .applicationReset
    }
}

/// A refused destructive call waiting for the person's answer. `retry` runs the same call again with
/// the confirmation set; it is nil-safe for a controller that went away (it holds `self` weakly).
struct DeviceEffectConfirmationRequest: Identifiable {
    let id = UUID()
    let effect: DeviceEffect
    let retry: @MainActor () -> Void
}

enum DeviceEffectConfirmation {
    /// The effect a `confirmation_required` refusal names, or nil for any other error.
    static func effect(in error: any Error) -> DeviceEffect? {
        guard let clientError = error as? TrailClientError,
              clientError.code == .confirmationRequired
        else { return nil }
        let wire = clientError.details.first { $0.key == "effect" }?.value ?? ""
        return DeviceEffect(wire: wire)
    }

    /// Runs `operation`; with `confirmed` the call carries the person's confirmation (`Trail-Confirm`).
    static func run<T>(
        confirmed: Bool,
        isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> T
    ) async throws -> T {
        guard confirmed else { return try await operation() }
        return try await TrailCallConfirmation.$isConfirmed.withValue(
            true,
            operation: operation,
            isolation: isolation
        )
    }
}

extension View {
    /// The confirmation dialog of a refused destructive change on a physical device. Confirm runs the request's
    /// retry; Cancel leaves the device untouched.
    func deviceEffectConfirmation(_ request: Binding<DeviceEffectConfirmationRequest?>) -> some View {
        confirmationDialog(
            request.wrappedValue.map { Text($0.effect.title) } ?? Text(verbatim: ""),
            isPresented: Binding(
                get: { request.wrappedValue != nil },
                set: { if !$0 { request.wrappedValue = nil } }
            ),
            titleVisibility: .visible,
            presenting: request.wrappedValue
        ) { pending in
            Button(role: pending.effect.isDestructive ? .destructive : nil) {
                request.wrappedValue = nil
                pending.retry()
            } label: {
                Text(pending.effect.confirmTitle)
            }
            Button("action.cancel", role: .cancel) {
                request.wrappedValue = nil
            }
        } message: { pending in
            Text(pending.effect.message)
        }
    }
}
