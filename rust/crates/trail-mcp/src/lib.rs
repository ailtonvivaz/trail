//! The Trail MCP server: the protocol over stdio, the tool catalog and the skill.

#![forbid(unsafe_code)]

pub mod agent_integration;
pub mod arguments;
pub mod catalog;
pub mod catalog_report;
pub mod client;
mod common;
pub mod confirmation;
pub mod human_input;
pub mod instructions;
pub mod observation_memory;
pub mod protocol;
pub mod publication;
pub mod result;
pub mod schema;
pub mod selection;
pub mod server;
pub mod service;
pub mod skill;
pub mod state_resources;
pub mod support;
pub mod tool;
pub mod tool_context;
mod tools;
pub mod toolsets;
pub mod values;

pub use catalog_report::TrailMcpCatalogReport;
pub use publication::{ToolDefinition, ToolHandler};
pub use selection::{DEFAULT_MAXIMUM_CONCURRENT_TOOL_CALLS, TrailMcpToolSelection, TrailMcpToolSelectionError};
pub use server::{ServerOptions, TrailMcpServer};
pub use tool::{Annotations, Tool};
pub use values::TrailToolset;
