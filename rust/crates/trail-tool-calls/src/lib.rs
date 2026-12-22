//! A tool call written down as a step of a batch or a Scenario: its value, the arguments each tool
//! takes, and the wire request it becomes. A bad step is refused here, before anything runs.

#![forbid(unsafe_code)]

mod step_reader;
mod tool_call_decoder;
mod tool_call_step;
mod tool_call_value;
mod tool_call_variables;
mod tool_spec;

pub use tool_call_decoder::ToolCallDecoder;
pub use tool_call_step::{
    ToolCall, ToolCallApplication, ToolCallAssertion, ToolCallError, ToolCallInput, ToolCallScroll, ToolCallStep,
    ToolCallWait,
};
pub use tool_call_value::{ToolCallObject, ToolCallValue};
pub use tool_call_variables::ToolCallVariables;
pub use tool_spec::ToolCallDefaults;
