import ArgumentParser

/// `--confirm` for a command whose effect on the device needs the person's yes: the daemon
/// answers `confirmation_required` until the call carries it. The person (or the agent that asked
/// them) passes it after reading the summary the refusal printed. One definition so every such
/// command says the same thing. The value is not an operation field: the command wraps its client
/// call in `TrailCallConfirmation.$isConfirmed.withValue(confirmation.confirm)` and the client
/// sends it as the `Trail-Confirm: true` header.
struct TrailConfirmationOptions: ParsableArguments {
    @Flag(
        name: .long,
        help: "Confirm the effect on the device. Without it the command stops and says what it would do."
    )
    var confirm = false
}
