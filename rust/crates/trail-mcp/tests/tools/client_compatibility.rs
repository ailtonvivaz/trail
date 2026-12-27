//! What real clients send at the start of a session.

use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use trail_mcp::tool_context::ToolContext;
use trail_mcp::{ServerOptions, TrailMcpServer, catalog};

use crate::tools::daemon::{FakeDaemon, Handlers};

fn server() -> TrailMcpServer {
    let daemon = FakeDaemon::new(Handlers::default());
    let context = ToolContext::new(daemon.clone(), None);
    let options = ServerOptions { version: "test".to_owned(), ..ServerOptions::default() };
    TrailMcpServer::new(catalog::definitions(context), Some(daemon), options)
}

/// Writes every message at once and returns the first `count` answers. The input stays open, like
/// stdin of a client that waits for them.
async fn answers(messages: &[String], count: usize) -> Vec<Value> {
    let (near, served) = tokio::io::duplex(4 * 1024 * 1024);
    let (read, write) = tokio::io::split(served);
    let serving = tokio::spawn(server().serve(BufReader::new(read), write));
    let (output, mut input) = tokio::io::split(near);
    let burst: String = messages.iter().map(|message| format!("{message}\n")).collect();
    input.write_all(burst.as_bytes()).await.unwrap();
    let mut lines = BufReader::new(output).lines();
    let mut answers = Vec::new();
    for _ in 0..count {
        let line = lines.next_line().await.unwrap().expect("the server is writing");
        answers.push(serde_json::from_str(&line).unwrap());
    }
    serving.abort();
    answers
}

#[tokio::test]
async fn codexs_initialize_with_object_valued_experimental_capabilities_is_accepted() {
    let codex = json!({
        "jsonrpc": "2.0", "id": 0, "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18",
            "capabilities": {
                "experimental": { "codex/auth-change": {} },
                "elicitation": { "form": {}, "url": {} },
            },
            "clientInfo": { "name": "codex-mcp-client", "title": "Codex", "version": "0.167.0" },
        },
    });
    let replies = answers(&[codex.to_string()], 1).await;
    assert_eq!(replies[0]["id"], 0);
    assert!(replies[0].get("error").is_none(), "{}", replies[0]);
    assert_eq!(replies[0]["result"]["protocolVersion"], "2025-06-18");
}

#[tokio::test]
async fn a_burst_of_initialize_initialized_and_tools_list_is_all_answered_initialize_first() {
    let burst = [
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"burst","version":"1"}}}"#,
        r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        r#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#,
    ]
    .map(str::to_owned);
    let replies = answers(&burst, 3).await;

    let ids: Vec<i64> = replies.iter().filter_map(|reply| reply["id"].as_i64()).collect();
    assert_eq!(ids.first(), Some(&1));
    let mut sorted = ids.clone();
    sorted.sort_unstable();
    assert_eq!(sorted, [1, 2, 3]);
    assert!(replies.iter().all(|reply| reply.get("result").is_some() && reply.get("error").is_none()));
}

#[tokio::test]
async fn end_of_input_answers_what_was_read_and_ends_the_server() {
    let (near, served) = tokio::io::duplex(4 * 1024 * 1024);
    let (read, write) = tokio::io::split(served);
    let serving = tokio::spawn(server().serve(BufReader::new(read), write));
    let (output, mut input) = tokio::io::split(near);
    let burst = concat!(
        r#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#,
        "\n",
        r#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
        "\n",
    );
    input.write_all(burst.as_bytes()).await.unwrap();
    input.shutdown().await.unwrap();

    let ended = tokio::time::timeout(std::time::Duration::from_secs(60), serving).await;
    ended.expect("the server ends with its input").unwrap().unwrap();
    let mut lines = BufReader::new(output).lines();
    let mut received = 0;
    while lines.next_line().await.unwrap().is_some() {
        received += 1;
    }
    assert_eq!(received, 2);
}
