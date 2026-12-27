//! Every test file of `trail-mcp` in one program: each program links the whole crate again.

#[path = "support/schema.rs"]
mod schema;
mod support;

mod catalog;
mod server;
mod skill;
#[path = "tools/main.rs"]
mod tools;
