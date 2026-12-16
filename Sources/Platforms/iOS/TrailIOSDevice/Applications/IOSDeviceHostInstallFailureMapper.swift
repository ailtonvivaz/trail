import Foundation
import TrailRuntime

/// What could be read from a failed `devicectl device install app`.
struct IOSDeviceHostInstallReading: Sendable, Hashable {
    /// The tool's own message, short, for the person.
    let message: String
    /// Everything the tool said about the failure (error text and standard error), for matching causes.
    let text: String
}

/// Reads and maps the failure of an install through `devicectl`.
///
/// The shape of the failure JSON has not been captured from a device, so nothing here depends on one layout: the `error` object (when
/// there is one) is walked for its strings, and the message is the first of the usual Foundation keys found
/// (`NSLocalizedDescription`, `localizedDescription`, `NSLocalizedFailureReason`, as a plain string or as
/// `{"string": ...}`), then the last line of standard error. Anything unknown still gives the general install error
/// that keeps the tool's message.
enum IOSDeviceHostInstallFailureMapper {
    static let messageLimit = 400
    static let textLimit = 4_000
    private static let messageKeys = ["NSLocalizedDescription", "localizedDescription", "NSLocalizedFailureReason"]
    private static let maximumDepth = 8

    static let fallbackMessage = "devicectl reported a failure without a message"

    static func read(_ failure: IOSDeviceHostInstallFailure) -> IOSDeviceHostInstallReading {
        let standardError = failure.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        var collected = Collected()
        if let data = failure.outputJSON, !data.isEmpty {
            do {
                let root = try JSONSerialization.jsonObject(with: data)
                if let object = root as? [String: Any], let error = object["error"] {
                    collect(error, key: nil, depth: 0, into: &collected)
                }
            } catch {
                IOSDeviceApplicationProvider.logger.debug(
                    "devicectl install output was not JSON",
                    ["error.type": .type(of: error), "error": .error(error)]
                )
            }
        }
        let lastLine = standardError.split(whereSeparator: \.isNewline).last.map(String.init)
        let chosen = messageKeys.compactMap { collected.byKey[$0] }.first ?? lastLine ?? fallbackMessage
        let text = (collected.strings + [standardError]).filter { !$0.isEmpty }.joined(separator: " | ")
        return IOSDeviceHostInstallReading(
            message: String(chosen.trimmingCharacters(in: .whitespacesAndNewlines).prefix(messageLimit)),
            text: String(text.prefix(textLimit))
        )
    }

    /// The error for a command that ran and failed. The device is untouched or unchanged as far as this says, and the
    /// Session goes on.
    static func trailError(_ failure: IOSDeviceHostInstallFailure, deviceID: DeviceID) -> TrailError {
        let details = [TrailErrorDetail(key: "deviceId", value: deviceID.rawValue)]
        if failure.termination.hasPrefix("signaled") {
            // The tool was killed, not finished: the transfer may have completed first.
            return TrailError(
                code: .actionOutcomeUnknown,
                message: "The install through CoreDevice was stopped before it finished. The app may still have "
                    + "reached the device: read the app list before installing again.",
                retryable: false,
                details: details
            ).generationIntact()
        }
        let reading = read(failure)

        if let diagnostic = IOSDeviceFailureMapper.map(reading.text, context: .install) {
            var withReason = details + [.init(key: "reason", value: diagnostic.code)]
            withReason += diagnostic.fields.map { TrailErrorDetail(key: $0.key, value: $0.value) }
            return TrailError(code: .invalidArgument, message: diagnostic.message, details: withReason)
                .generationIntact()
        }
        let lowered = reading.text.lowercased()
        if matchesLocked(lowered) {
            return TrailError(
                code: .deviceNotReady,
                message: "The device is locked, so the app could not be installed. Ask the user to unlock it, then "
                    + "retry. Trail never unlocks a device.",
                retryable: true,
                details: details + [.init(key: "reason", value: PhysicalDeviceDiagnostic.requiresUnlock.rawValue)]
            ).generationIntact()
        }
        if matchesUnavailable(lowered) {
            return TrailError(
                code: .deviceNotReady,
                message: "CoreDevice cannot reach the device right now, so the app could not be installed. Check "
                    + "the cable or the Wi-Fi connection, then retry.",
                retryable: true,
                details: details + [.init(key: "reason", value: PhysicalDeviceDiagnostic.deviceDisconnected.rawValue)]
            ).generationIntact()
        }
        return TrailError(
            code: .capabilityUnavailable,
            message: "Installing the app through CoreDevice failed: \(reading.message)",
            details: details + [.init(key: "reason", value: IOSDeviceFailureContainment.deviceRefusedReason)]
        ).generationIntact()
    }

    /// A command that started and was stopped: the app may be on the device.
    static func interruption(_ kind: IOSDeviceHostInstallInterruption, deviceID: DeviceID) -> TrailError {
        let message = switch kind {
        case .timedOut:
            "The install through CoreDevice did not finish in time. The app may still have reached the device: "
                + "read the app list before installing again."
        case .cancelled:
            "The install through CoreDevice was cancelled after it started. The app may still have reached the "
                + "device: read the app list before installing again."
        }
        return TrailError(
            code: .actionOutcomeUnknown,
            message: message,
            retryable: false,
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        ).generationIntact()
    }

    // The wording of these causes has not been captured from a device: they are matched on the tool's text, the way `IOSDeviceFailureMapper` matches the library's, and fall back to the general error.
    private static func matchesLocked(_ text: String) -> Bool {
        ["device is locked", "device was locked", "device locked", "locked device", "passcode", "unlock the device"]
            .contains { text.contains($0) }
    }

    private static func matchesUnavailable(_ text: String) -> Bool {
        ["not connected", "no devices matched", "device is unavailable", "could not connect", "unable to connect"]
            .contains { text.contains($0) }
    }

    private struct Collected {
        var strings: [String] = []
        var byKey: [String: String] = [:]
    }

    private static func collect(_ value: Any, key: String?, depth: Int, into collected: inout Collected) {
        guard depth <= maximumDepth else { return }
        if let string = value as? String {
            guard !string.isEmpty else { return }
            collected.strings.append(string)
            if let key, messageKeys.contains(key), collected.byKey[key] == nil { collected.byKey[key] = string }
        } else if let object = value as? [String: Any] {
            for childKey in object.keys.sorted() {
                // `{"NSLocalizedDescription": {"string": "..."}}`: the text belongs to the outer key.
                let effective = childKey == "string" ? key : childKey
                collect(object[childKey] as Any, key: effective, depth: depth + 1, into: &collected)
            }
        } else if let array = value as? [Any] {
            for element in array { collect(element, key: key, depth: depth + 1, into: &collected) }
        }
    }
}
