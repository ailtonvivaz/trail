import SwiftUI
import TrailClient

/// Why a Scenario file or a step is not right, in the person's language. The daemon's own messages are
/// technical English for agents; here the code picks the words.
public enum ScenarioFailureWording {
    /// Why a step failed.
    public static func step(_ step: TrailScenarioRun.Step) -> LocalizedStringResource {
        switch step.code {
        case "sync_timeout": step.tool == "wait_for_settled" ? "scenario.failure.kept_changing" : "scenario.failure.wait_timeout"
        case "assertion_failed": "scenario.failure.check"
        case TrailClientErrorCode.targetNotFound.rawValue?: "scenario.failure.not_found"
        case TrailClientErrorCode.targetAmbiguous.rawValue?: "scenario.failure.ambiguous"
        case TrailClientErrorCode.targetNotActionable.rawValue?: "scenario.failure.not_actionable"
        case TrailClientErrorCode.scrollContainerNotFound.rawValue?: "scenario.failure.no_scroll"
        case TrailClientErrorCode.applicationNotInstalled.rawValue?: "scenario.failure.not_installed"
        default: failure(code: step.code)
        }
    }

    /// Why the Run itself ended, before or between steps.
    public static func run(_ failure: TrailScenarioRun.Failure) -> LocalizedStringResource {
        self.failure(code: failure.code)
    }

    private static func failure(code: String?) -> LocalizedStringResource {
        guard let code = code.flatMap(TrailClientErrorCode.init(rawValue:)) else { return "scenario.failure.other" }
        if code == .cancelled { return "scenario.failure.stopped" }
        return TrailErrorWording.entry(for: code).text
    }

    /// What is wrong at one place of the file.
    public static func diagnostic(_ diagnostic: TrailScenarioDiagnostic) -> LocalizedStringResource {
        let name = diagnostic.path.split(separator: ".").last.map(String.init) ?? diagnostic.path
        return switch diagnostic.code {
        case "syntax": "scenario.error.syntax"
        case "duplicateKey": "scenario.error.duplicate_key"
        case "unknownKey": "scenario.error.unknown_key \(name)"
        case "unknownTool": "scenario.error.unknown_action \(name)"
        case "missingTool": "scenario.error.missing_action"
        case "multipleTools": "scenario.error.multiple_actions"
        case "missingKey": name.isEmpty ? "scenario.error.empty" : "scenario.error.missing_key \(name)"
        // The step as a whole, not one argument of it.
        case "invalidValue": name.hasPrefix("steps[") ? "scenario.error.invalid_step" : "scenario.error.invalid_value \(name)"
        case "undeclaredVariable": "scenario.error.undeclared_variable"
        case "tooLarge": diagnostic.limit.map(tooLarge) ?? "scenario.error.other"
        default: "scenario.error.other"
        }
    }

    /// Which limit the file crosses, with the limit itself.
    static func tooLarge(_ limit: TrailScenarioLimit) -> LocalizedStringResource {
        let bytes = Int64(limit.maximum).formatted(.byteCount(style: .memory))
        return switch limit.kind {
        case "fileSize": "scenario.error.too_large.file_size \(bytes)"
        case "text": "scenario.error.too_large.text \(bytes)"
        case "nesting": "scenario.error.too_large.nesting \(limit.maximum)"
        case "aliases": "scenario.error.too_large.aliases \(limit.maximum)"
        case "nodes": "scenario.error.too_large.nodes"
        case "steps": "scenario.error.too_large.steps \(limit.maximum)"
        case "variables": "scenario.error.too_large.variables \(limit.maximum)"
        default: "scenario.error.other"
        }
    }
}
