//! A server over any client double: a test calls a published tool through `tools/call`. The fake
//! daemon of `daemon.rs` scripts the drive loop only; each suite here brings the double of the
//! operations it exercises.

use std::sync::{Arc, Mutex};

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, DuplexStream, Lines, ReadHalf, WriteHalf};
use trail_client_models::ResponseMetadata;
use trail_mcp::client::TrailMcpClient;
use trail_mcp::tool_context::ToolContext;
use trail_mcp::{ServerOptions, TrailMcpServer, TrailMcpToolSelection, catalog};

use crate::tools::daemon::{Outcome, model, tool};
use crate::tools::schema;

/// What a client double was asked, in order.
pub struct Log<T>(Mutex<Vec<T>>);

impl<T> Default for Log<T> {
    fn default() -> Self {
        Self(Mutex::new(Vec::new()))
    }
}

impl<T: Clone> Log<T> {
    pub fn push(&self, entry: T) {
        self.0.lock().unwrap().push(entry);
    }

    pub fn entries(&self) -> Vec<T> {
        self.0.lock().unwrap().clone()
    }
}

/// One initialized server over the whole catalog.
pub struct Session {
    input: WriteHalf<DuplexStream>,
    output: Lines<BufReader<ReadHalf<DuplexStream>>>,
    next_id: u64,
}

impl Session {
    pub async fn start(client: Arc<dyn TrailMcpClient>, environment_device_id: Option<&str>) -> Self {
        let context = ToolContext::new(client.clone(), environment_device_id.map(str::to_owned));
        let server = TrailMcpServer::new(catalog::definitions(context), Some(client), ServerOptions::default());
        Self::serving(server).await
    }

    /// A session that follows the daemon's toolsets, publishing also `tool_names`.
    pub async fn following(client: Arc<dyn TrailMcpClient>, tool_names: &[&str]) -> Self {
        let context = ToolContext::new(client.clone(), None);
        let names = tool_names.iter().map(|name| (*name).to_owned()).collect();
        let selection = TrailMcpToolSelection::new(None, false, names);
        let server =
            TrailMcpServer::following(catalog::definitions(context), selection, client, ServerOptions::default());
        Self::serving(server).await
    }

    async fn serving(server: TrailMcpServer) -> Self {
        let (near, served) = tokio::io::duplex(4 * 1024 * 1024);
        let (read, write) = tokio::io::split(served);
        tokio::spawn(server.serve(BufReader::new(read), write));
        let (output, input) = tokio::io::split(near);
        let mut session = Self { input, output: BufReader::new(output).lines(), next_id: 0 };
        session.request("initialize", json!({ "protocolVersion": "2025-06-18", "capabilities": {} })).await;
        session
    }

    /// Sends one request and waits for its reply.
    pub async fn request(&mut self, method: &str, params: Value) -> Value {
        self.next_id += 1;
        let message = json!({ "jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params });
        self.input.write_all(format!("{message}\n").as_bytes()).await.unwrap();
        loop {
            let line = self.output.next_line().await.unwrap().expect("the server is writing");
            let reply: Value = serde_json::from_str(&line).unwrap();
            if reply["id"] == self.next_id {
                return reply;
            }
        }
    }

    /// Calls a tool. A successful answer must match the tool's published output schema.
    pub async fn call(&mut self, name: &str, arguments: Value) -> Outcome {
        let reply = self.request("tools/call", json!({ "name": name, "arguments": arguments })).await;
        let outcome = Outcome { result: reply["result"].clone() };
        assert!(!outcome.result.is_null(), "{name}: {reply}");
        if !outcome.is_error()
            && let Some(expected) = tool(name).output_schema
        {
            let violations = schema::violations(&outcome.result["structuredContent"], &expected);
            assert!(violations.is_empty(), "{name} output violates its schema: {violations:?}");
        }
        outcome
    }

    /// Calls whichever of `names` accepts the call's operation, as [`route`] picks it.
    pub async fn routed(&mut self, names: &[&str], arguments: Value) -> Outcome {
        let name = route(names, &arguments);
        self.call(name, arguments).await
    }
}

/// The published tool a call goes to among the tools one body is split into: the one accepting its
/// `operation` (or `action`); a call naming no operation, or one none accepts, goes to the tool with
/// the shortest name, as a client calling that name would.
pub fn route<'a>(names: &[&'a str], arguments: &Value) -> &'a str {
    let discriminator = if arguments.get("action").is_some() { "action" } else { "operation" };
    let accepting = arguments[discriminator].as_str().and_then(|operation| {
        names.iter().find(|name| operations(&tool(name).input_schema, discriminator).iter().any(|one| one == operation))
    });
    accepting.or_else(|| names.iter().min_by_key(|name| name.len())).copied().expect("a tool")
}

/// The words `discriminator` accepts in a schema, at the root and in each branch.
pub fn operations(schema: &Value, discriminator: &str) -> Vec<String> {
    let mut found = Vec::new();
    let property = &schema["properties"][discriminator];
    found.extend(property["const"].as_str().map(str::to_owned));
    found.extend(property["enum"].as_array().into_iter().flatten().filter_map(Value::as_str).map(str::to_owned));
    for combinator in ["oneOf", "anyOf"] {
        for branch in schema[combinator].as_array().into_iter().flatten() {
            found.extend(operations(branch, discriminator));
        }
    }
    found
}

/// The branches of a schema that is a choice, or the schema itself.
pub fn branches(schema: &Value) -> Vec<Value> {
    schema["oneOf"].as_array().or_else(|| schema["anyOf"].as_array()).cloned().unwrap_or_else(|| vec![schema.clone()])
}

/// The property names of an object schema.
pub fn property_names(schema: &Value) -> std::collections::BTreeSet<String> {
    schema["properties"].as_object().into_iter().flatten().map(|(name, _)| name.clone()).collect()
}

/// The names in a list of strings, as a set.
pub fn set<const N: usize>(names: [&str; N]) -> std::collections::BTreeSet<String> {
    names.into_iter().map(str::to_owned).collect()
}

/// The metadata of an answer correlated as `correlation_id`.
pub fn response_metadata(correlation_id: &str) -> ResponseMetadata {
    model(json!({ "protocolVersion": { "major": 0, "minor": 5 }, "correlationId": correlation_id }))
}
