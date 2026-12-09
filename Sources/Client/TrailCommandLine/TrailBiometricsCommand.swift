import ArgumentParser
import TrailClient

struct BiometricsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "biometrics",
        abstract: "Inspect or control device biometrics.",
        subcommands: [Prompt.self, Enrollment.self, Enroll.self, Unenroll.self, Match.self, NonMatch.self]
    )

    struct Prompt: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "prompt",
            abstract: "Detect the active biometric prompt."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await runBiometricsCommand(command: "biometrics.prompt", device: device, json: json) {
                environment, deviceID in
                let result = try await environment.detectBiometricPrompt(deviceID)
                let anchor = result.anchor.map {
                    " anchor=\($0.x),\($0.y),\($0.width),\($0.height)"
                } ?? ""
                let human = if !result.active {
                    "No biometric prompt active."
                } else if result.purpose == .enrollment {
                    "Settings is enrolling a \(result.modality.rawValue) and waits for the sensor: "
                        + "`trail biometrics match` touches it once."
                } else {
                    "\(result.modality.rawValue) prompt active\(anchor)"
                }
                return (result, human)
            }
        }
    }

    struct Enrollment: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "enrollment",
            abstract: "Read biometric enrollment."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await runBiometricsCommand(command: "biometrics.enrollment", device: device, json: json) {
                environment, deviceID in
                let result = try await environment.biometricEnrollment(deviceID)
                return (result, enrollmentText(result))
            }
        }
    }

    struct Enroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "enroll",
            abstract: "Enable biometric enrollment and confirm it."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await setEnrollment(true, command: "biometrics.enroll", device: device, json: json)
        }
    }

    struct Unenroll: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unenroll",
            abstract: "Disable biometric enrollment and confirm it."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await setEnrollment(false, command: "biometrics.unenroll", device: device, json: json)
        }
    }

    struct Match: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "match",
            abstract: "Publish a matching biometric response."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await respond(.match, command: "biometrics.match", device: device, json: json)
        }
    }

    struct NonMatch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "non-match",
            abstract: "Publish a non-matching biometric response."
        )
        @Option(name: .long, help: TrailCLIHelp.device) var device: String?
        @Flag(name: .long, help: "Emit one stable JSON result envelope.") var json = false

        mutating func run() async throws {
            try await respond(.nonMatch, command: "biometrics.non-match", device: device, json: json)
        }
    }
}

/// "Touch ID enrolled." (or "Fingerprint enrolled." on Android) when the daemon names the
/// sensor, "Biometrics enrolled." otherwise.
private func enrollmentText(_ result: BiometricEnrollmentResult) -> String {
    let android = result.deviceID.hasPrefix("android-")
    let name = switch result.sensor {
    case .face: "Face ID"
    case .fingerprint: android ? "Fingerprint" : "Touch ID"
    case .iris: "Optic ID"
    case .unknown, .some(BiometricModality.none), nil: "Biometrics"
    }
    return result.enrolled ? "\(name) enrolled." : "\(name) not enrolled."
}

private func setEnrollment(
    _ enrolled: Bool,
    command: String,
    device: String?,
    json: Bool
) async throws {
    try await runBiometricsCommand(command: command, device: device, json: json) {
        environment, deviceID in
        let result = try await environment.setBiometricEnrollment(deviceID, enrolled)
        return (result, enrollmentText(result))
    }
}

private func respond(
    _ outcome: BiometricMatchOutcome,
    command: String,
    device: String?,
    json: Bool
) async throws {
    try await runBiometricsCommand(command: command, device: device, json: json) {
        environment, deviceID in
        let result = try await environment.respondToBiometricPrompt(deviceID, outcome)
        return (result, "Published biometric \(outcome.rawValue).")
    }
}

private func runBiometricsCommand<Payload: Encodable & Sendable>(
    command: String,
    device: String?,
    json: Bool,
    operation: @escaping @Sendable (
        TrailCommandEnvironment,
        String
    ) async throws -> (Payload, String)
) async throws {
    try await runCommand(command: command, json: json) { environment, output in
        let selected = try await selectDevice(
            explicitDeviceID: device,
            environment: environment,
            output: output
        )
        let (payload, human) = try await operation(environment, selected.deviceID)
        try output.success(command: command, payload: payload, json: json, human: human)
    }
}
