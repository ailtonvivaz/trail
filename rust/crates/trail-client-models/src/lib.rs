//! What a Trail client shows: the result types of the CLI and the MCP server, with the exact JSON
//! they print, and how each is read from the wire.

#![forbid(unsafe_code)]

mod appium;
pub mod basics;
pub mod tools;

pub use appium::*;

pub use basics::*;
pub use tools::*;
