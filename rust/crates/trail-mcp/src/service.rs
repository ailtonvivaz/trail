//! Runs Trail's MCP server over standard input and output.

use crate::server::TrailMcpServer;

/// Runs until stdin reaches EOF or the host asks the process to stop. Constructing the server does
/// not discover devices or start the daemon; those stay lazy inside tool calls.
pub async fn run_stdio(server: TrailMcpServer) -> std::io::Result<()> {
    let input = tokio::io::BufReader::new(tokio::io::stdin());
    tokio::select! {
        served = server.serve(input, tokio::io::stdout()) => served,
        _ = trail_host::shutdown::requested() => Ok(()),
    }
}
