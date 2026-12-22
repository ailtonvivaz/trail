//! Runs Trail's MCP server over standard input and output.

use std::sync::Arc;

use trail_client::{ClientIdentityDetector, TrailClient};

use crate::catalog;
use crate::selection::{TrailMcpToolSelection, TrailMcpToolSelectionError};
use crate::server::{ServerOptions, TrailMcpServer};
use crate::tool_context::ToolContext;

/// The server of `trail mcp`: the whole catalog over `client`, publishing the toolsets of the
/// selection (or the daemon's, read when the server starts) and following their changes. Building it
/// does not discover devices or start the daemon; those stay lazy inside tool calls.
///
/// `environment_device_id` is the device the environment names (`TRAIL_DEVICE`).
pub fn server(
    client: TrailClient,
    environment_device_id: Option<String>,
    selection: TrailMcpToolSelection,
    maximum_concurrent_tool_calls: usize,
) -> Result<TrailMcpServer, TrailMcpToolSelectionError> {
    catalog::validate(&selection, &catalog::current())?;
    let named = client.clone();
    let options = ServerOptions {
        maximum_concurrent_tool_calls,
        // The mirror shows who drives the device: the agent behind this MCP server.
        client_named: Arc::new(move |client_info_name: &str| {
            named.set_client_name(ClientIdentityDetector::mcp_display_name(client_info_name).as_deref());
        }),
        ..ServerOptions::default()
    };
    let client = Arc::new(client);
    let definitions = catalog::definitions(ToolContext::new(client.clone(), environment_device_id));
    Ok(TrailMcpServer::following(definitions, selection, client, options))
}

/// Runs until stdin reaches EOF or the host asks the process to stop.
pub async fn run_stdio(server: TrailMcpServer) -> std::io::Result<()> {
    let input = tokio::io::BufReader::new(tokio::io::stdin());
    tokio::select! {
        served = server.serve(input, tokio::io::stdout()) => served,
        _ = trail_host::shutdown::requested() => Ok(()),
    }
}
