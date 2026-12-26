//! The short results the CLI and the MCP server both answer with.

mod action_batch_brief;
mod action_brief;
mod application_brief;
mod device_list_brief;
mod screen_brief;
mod screen_info_brief;
mod scroll_brief;
mod synchronization_brief;

pub use action_batch_brief::*;
pub use action_brief::*;
pub use application_brief::*;
pub use device_list_brief::*;
pub use screen_brief::*;
pub use screen_info_brief::*;
pub use scroll_brief::*;
pub use synchronization_brief::*;
