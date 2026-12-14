import Foundation
import TrailAPITypes

/// One decoded step: the tool call as the wire request of that tool's own call would carry it, so the
/// daemon maps and runs it through the same code as the single call.
package struct ToolCallStep: Sendable, Hashable {
    package let index: Int
    /// The tool name as written (`fill`).
    package let tool: String
    package let id: String?
    package let title: String?
    /// The step's implicit wait and settle, from the `timeout` key.
    package let timeoutMilliseconds: Int?
    /// The step in a few words, before any `${NAME}` is replaced: `fill @e3`, `tap "Save"`.
    package let summary: String
    package let call: ToolCall
    /// The `${NAME}` placeholders the step uses.
    package let variables: Set<String>
}

/// What a step does, in wire terms.
package enum ToolCall: Sendable, Hashable {
    case input(ToolCallInput)
    case wait(ToolCallWait)
    case assertElement(ToolCallAssertion)
    case scroll(ToolCallScroll)
    case application(ToolCallApplication)
}

package struct ToolCallInput: Sendable, Hashable {
    package let action: Components.Schemas.InputAction
    /// Nil when the step did not say: the executor applies its default.
    package let completion: Components.Schemas.InputCompletionPolicy?
    package let scrollIntoView: Bool
    package let expectScreenReader: Components.Schemas.ScreenReaderExpectation?
    /// Whether the action names an element (it waits for it to be actionable first).
    package let targetsElement: Bool
}

package struct ToolCallWait: Sendable, Hashable {
    package let applicationID: String?
    package let policy: Components.Schemas.InputCompletionPolicy
    package let element: Components.Schemas.ElementWaitCondition?
}

package struct ToolCallAssertion: Sendable, Hashable {
    package let applicationID: String?
    package let element: Components.Schemas.ElementWaitCondition
    package let timeoutMilliseconds: Int?
    package let pollIntervalMilliseconds: Int?
}

package struct ToolCallScroll: Sendable, Hashable {
    package let applicationID: String?
    package let until: Components.Schemas.ElementWaitCondition?
    package let direction: Components.Schemas.ScrollDirection?
    package let within: Components.Schemas.ElementQuery?
    package let maxSwipes: Int?
    package let timeoutMilliseconds: Int?
    package let expectScreenReader: Components.Schemas.ScreenReaderExpectation?
}

package struct ToolCallApplication: Sendable, Hashable {
    package let operation: Components.Schemas.ApplicationOperation
    package let applicationID: String?
    package let url: String?
    package let relaunch: Bool?
    package let arguments: [String]?
}

/// A step that cannot run, said before anything runs: which step, which tool and which argument.
package struct ToolCallError: Error, Sendable, Hashable {
    package let step: Int
    package let tool: String?
    package let field: String?
    package let message: String

    package init(step: Int, tool: String?, field: String? = nil, message: String) {
        self.step = step
        self.tool = tool
        self.field = field
        self.message = message
    }

    /// `Step 3 (fill): ...`, steps counted from 1 as a person reads them.
    package var description: String {
        let tool = tool.map { " (\($0))" } ?? ""
        return "Step \(step + 1)\(tool): \(message)"
    }
}
