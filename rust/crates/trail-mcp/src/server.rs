//! The MCP server: one JSON-RPC message per line in, replies and notifications out.
//!
//! `initialize` is answered before the next line is read, so a client that writes it and its next
//! requests in one burst loses none of them. Tool calls and resource reads run in their own tasks,
//! which a `notifications/cancelled` drops without a response.

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use async_trait::async_trait;
use serde_json::{Map, Value, json};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, oneshot};
use tokio::task::{AbortHandle, JoinSet};
use trail_base::{
    ContinuousRuntimeClock, OwnedTask, RuntimeDeadlineOutcome, SharedClock, with_runtime_deadline,
};
use trail_client::{
    TrailCallConfirmation, TrailClientErrorCode, TrailProgress, TrailProgressReporter,
};
use trail_logging::{Area, LogValue, Logger};

use crate::client::TrailMcpClient;
use crate::confirmation::{CONFIRM_ARGUMENT, USER_DECISION_KEY};
use crate::human_input::{
    ClientSupport, DaemonConfirmation, ElicitationAnswer, Elicitor, Gate, TrailMcpHumanInput,
    is_canonical_device_id, requires_confirmation,
};
use crate::instructions;
use crate::protocol::{self, Incoming, RequestId, RpcError};
use crate::publication::{Publication, ToolDefinition};
use crate::result::{self, CallToolResult, ToolFailure};
use crate::selection::{DEFAULT_MAXIMUM_CONCURRENT_TOOL_CALLS, TrailMcpToolSelection};
use crate::skill;
use crate::state_resources::{self, TrailMcpStateResources};
use crate::toolsets::{self, HOW_TO_ENABLE, SESSION_TOOLSETS, Toolsets};
use crate::values::TrailToolset;

static LOG: Logger = Logger::new(Area::Mcp, "server");

pub const CONCURRENCY_LIMIT_ERROR_CODE: i32 = -32_050;
/// How often a long call repeats its progress: well inside the idle window after which an agent
/// (Claude Code) gives up on a call that says nothing.
pub const DEFAULT_PROGRESS_HEARTBEAT: Duration = Duration::from_secs(5);
pub const INITIAL_TOOLSETS_DEADLINE: Duration = Duration::from_secs(3);
/// `_meta` key carrying the daemon coexistence notice on a tool result. It never touches
/// `structuredContent`, so no tool's `outputSchema` changes.
pub const DAEMON_NOTICE_METADATA_KEY: &str = "trail/daemonNotice";

/// Told the MCP client's `clientInfo.name` once `initialize` arrives.
pub type ClientNamed = Arc<dyn Fn(&str) + Send + Sync>;

pub struct ServerOptions {
    pub version: String,
    pub maximum_concurrent_tool_calls: usize,
    pub progress_heartbeat: Duration,
    pub clock: SharedClock,
    pub client_named: ClientNamed,
}

impl Default for ServerOptions {
    fn default() -> Self {
        Self {
            version: "development".to_owned(),
            maximum_concurrent_tool_calls: DEFAULT_MAXIMUM_CONCURRENT_TOOL_CALLS,
            progress_heartbeat: DEFAULT_PROGRESS_HEARTBEAT,
            clock: ContinuousRuntimeClock::shared(),
            client_named: Arc::new(|_| {}),
        }
    }
}

pub struct TrailMcpServer {
    publication: Publication,
    /// The client whose toolsets the server follows; `None` when the tools are fixed.
    toolsets_client: Option<Arc<dyn TrailMcpClient>>,
    state_client: Option<Arc<dyn TrailMcpClient>>,
    options: ServerOptions,
}

impl TrailMcpServer {
    /// Publishes exactly `definitions` and never reads the daemon's toolsets.
    pub fn new(
        definitions: Vec<ToolDefinition>,
        state_client: Option<Arc<dyn TrailMcpClient>>,
        options: ServerOptions,
    ) -> Self {
        Self {
            publication: Publication::fixed(definitions),
            toolsets_client: None,
            state_client,
            options,
        }
    }

    /// Publishes the toolsets of `selection`: pinned by the command line, or else the daemon's, read
    /// when the server starts and followed through the `toolsets` topic (the tool list then changes
    /// in place).
    pub fn following(
        catalog: Vec<ToolDefinition>,
        selection: TrailMcpToolSelection,
        state_client: Arc<dyn TrailMcpClient>,
        options: ServerOptions,
    ) -> Self {
        let toolsets_client = (!selection.is_pinned()).then(|| state_client.clone());
        let enabled = selection.starting_toolsets();
        Self {
            publication: Publication::new(catalog, selection, enabled),
            toolsets_client,
            state_client: Some(state_client),
            options,
        }
    }

    /// Serves until `input` ends. Dropping the future stops every call in flight.
    pub async fn serve<R, W>(mut self, input: R, output: W) -> std::io::Result<()>
    where
        R: AsyncBufRead + Unpin + Send,
        W: AsyncWrite + Unpin + Send + 'static,
    {
        // The instructions name the toolsets that are off, so the daemon's are read before the
        // initialize response can be built.
        let known = self.resolve_initial_toolsets().await;
        let instructions = instructions::instructions(self.publication.enabled_toolsets(), known);

        let (outgoing, mut queue) = mpsc::unbounded_channel::<Value>();
        let writer = OwnedTask::spawn(async move {
            let mut output = output;
            while let Some(message) = queue.recv().await {
                let mut line = message.to_string().into_bytes();
                line.push(b'\n');
                output.write_all(&line).await?;
                output.flush().await?;
            }
            Ok::<(), std::io::Error>(())
        });
        let shared = Arc::new(Shared {
            publication: Mutex::new(self.publication),
            outgoing: Mutex::new(Some(outgoing)),
            pending: Mutex::new(HashMap::new()),
            running: Mutex::new(HashMap::new()),
            support: Arc::new(ClientSupport::default()),
            active_tool_calls: AtomicUsize::new(0),
            resources: self
                .state_client
                .as_ref()
                .map(|client| TrailMcpStateResources {
                    client: client.clone(),
                }),
            client: self.state_client,
            instructions,
            skill_files: skill::files(),
            options: self.options,
        });
        let follower = self
            .toolsets_client
            .map(|client| OwnedTask::spawn(follow_toolsets(shared.clone(), client)));

        let mut tasks = JoinSet::new();
        let mut initialized = false;
        let mut lines = input.split(b'\n');
        let read = loop {
            let line = match lines.next_segment().await {
                Ok(Some(line)) => line,
                Ok(None) => break Ok(()),
                Err(error) => break Err(error),
            };
            if line.iter().all(u8::is_ascii_whitespace) {
                continue;
            }
            shared.receive(&line, &mut initialized, &mut tasks);
            while tasks.try_join_next().is_some() {}
        };

        drop(follower);
        // The input ended: no call in flight has anybody left to answer it.
        tasks.shutdown().await;
        lock(&shared.pending).clear();
        lock(&shared.outgoing).take();
        if let Some(written) = writer.await {
            written?;
        }
        read
    }

    /// Reads the daemon's toolsets for a session that follows them; false when the daemon did not
    /// answer, which leaves the default (`basic` only) and the reason in the debug log.
    async fn resolve_initial_toolsets(&mut self) -> bool {
        let Some(client) = self.toolsets_client.clone() else {
            return true;
        };
        // The client waits for `initialize` until this returns: a slow or starting daemon must not
        // hold the session, so the read gets a short deadline and the topic catches up.
        let clock = self.options.clock.clone();
        let deadline = trail_base::monotonic_deadline(INITIAL_TOOLSETS_DEADLINE, clock.now());
        let failure =
            match with_runtime_deadline(deadline, clock, async move { client.toolsets().await })
                .await
            {
                RuntimeDeadlineOutcome::Completed(Ok(settings)) => {
                    self.publication.update(enabled_toolsets(&settings));
                    return true;
                }
                RuntimeDeadlineOutcome::Completed(Err(error)) => error.code.as_str(),
                RuntimeDeadlineOutcome::TimedOut => "timeout",
            };
        LOG.debug(
            "Trail MCP could not read the toolsets; publishing the default",
            &[("error", LogValue::public(failure))],
        );
        self.publication.update(toolsets::default_toolsets());
        false
    }
}

/// The enabled toolsets of a settings document. An id this client does not know (a newer daemon) is
/// skipped.
fn enabled_toolsets(settings: &Value) -> Toolsets {
    settings["enabled"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter_map(TrailToolset::from_raw)
        .collect()
}

/// Follows the `toolsets` topic: every change recomputes what is published and tells the client.
async fn follow_toolsets(shared: Arc<Shared>, client: Arc<dyn TrailMcpClient>) {
    let mut observations = client.observe_toolsets();
    while let Some(observed) = observations.next().await {
        match observed {
            Ok(observed) if observed.stale => {}
            Ok(observed) => {
                let notify = {
                    let mut publication = lock(&shared.publication);
                    publication.update(enabled_toolsets(&observed.value))
                        && publication.client_initialized
                };
                if notify {
                    shared.send(protocol::notification(
                        "notifications/tools/list_changed",
                        None,
                    ));
                }
            }
            Err(error) => {
                LOG.debug(
                    "Trail MCP stopped following the toolsets",
                    &[("error", LogValue::public(error.code.as_str()))],
                );
                return;
            }
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

type Pending = oneshot::Sender<Result<Value, String>>;

struct Shared {
    publication: Mutex<Publication>,
    /// `None` once the server stopped writing.
    outgoing: Mutex<Option<mpsc::UnboundedSender<Value>>>,
    /// Requests sent to the client, awaiting its answer.
    pending: Mutex<HashMap<RequestId, Pending>>,
    running: Mutex<HashMap<RequestId, AbortHandle>>,
    support: Arc<ClientSupport>,
    active_tool_calls: AtomicUsize,
    resources: Option<TrailMcpStateResources>,
    client: Option<Arc<dyn TrailMcpClient>>,
    instructions: String,
    skill_files: Vec<skill::File>,
    options: ServerOptions,
}

/// One of the concurrent tool calls, counted while it lives.
struct CallSlot(Arc<Shared>);

impl Drop for CallSlot {
    fn drop(&mut self) {
        self.0.active_tool_calls.fetch_sub(1, Ordering::AcqRel);
    }
}

struct ClientElicitor(Arc<Shared>);

#[async_trait]
impl Elicitor for ClientElicitor {
    async fn elicit(
        &self,
        message: String,
        requested_schema: Value,
    ) -> Result<ElicitationAnswer, ToolFailure> {
        let id = RequestId::random();
        let (sender, receiver) = oneshot::channel();
        lock(&self.0.pending).insert(id.clone(), sender);
        // A dropped call forgets its question.
        let shared = self.0.clone();
        let forgotten = id.clone();
        let _forget = trail_base::OnDrop::new(move || {
            lock(&shared.pending).remove(&forgotten);
        });
        self.0.send(protocol::request(
            &id,
            "elicitation/create",
            json!({ "message": message, "requestedSchema": requested_schema }),
        ));
        let answer = match receiver.await {
            Ok(Ok(answer)) => answer,
            Ok(Err(message)) => {
                LOG.debug(
                    "The client refused a question",
                    &[("error", LogValue::private(&message))],
                );
                return Err(ToolFailure::Unexpected("ElicitationError"));
            }
            Err(error) => {
                LOG.debug(
                    "No answer to a question",
                    &[("error", LogValue::error(&error))],
                );
                return Err(ToolFailure::Cancelled);
            }
        };
        match answer["action"].as_str() {
            Some(action @ ("accept" | "decline" | "cancel")) => Ok(ElicitationAnswer {
                action: action.to_owned(),
                content: answer["content"].as_object().cloned().unwrap_or_default(),
            }),
            _ => Err(ToolFailure::Unexpected("ElicitationError")),
        }
    }
}

impl Shared {
    fn send(&self, message: Value) {
        if let Some(outgoing) = lock(&self.outgoing).as_ref()
            && outgoing.send(message).is_err()
        {
            LOG.debug("Trail MCP output is closed; a message was dropped", &[]);
        }
    }

    fn reply(&self, id: &RequestId, outcome: Result<Value, RpcError>) {
        self.send(protocol::response(id, outcome));
    }

    fn receive(self: &Arc<Self>, line: &[u8], initialized: &mut bool, tasks: &mut JoinSet<()>) {
        match serde_json::from_slice::<Value>(line) {
            Ok(Value::Array(items)) => self.receive_batch(items, initialized, tasks),
            Ok(value) => self.dispatch(protocol::classify(value), initialized, tasks),
            Err(error) => {
                LOG.debug(
                    "Trail MCP received a line that is not JSON",
                    &[("error", LogValue::error(&error))],
                );
                self.dispatch(Incoming::Invalid { id: None }, initialized, tasks);
            }
        }
    }

    fn dispatch(
        self: &Arc<Self>,
        message: Incoming,
        initialized: &mut bool,
        tasks: &mut JoinSet<()>,
    ) {
        match message {
            Incoming::Request { id, method, params } => {
                if let Err(error) = check_initialized(&method, *initialized) {
                    self.reply(&id, Err(error));
                } else if matches!(method.as_str(), "tools/call" | "resources/read") {
                    let shared = self.clone();
                    let key = id.clone();
                    // Held while spawning, so the task cannot finish before it is listed.
                    let mut running = lock(&self.running);
                    let handle = tasks.spawn(async move {
                        let outcome = shared.clone().perform(&method, params).await;
                        lock(&shared.running).remove(&id);
                        shared.reply(&id, outcome);
                    });
                    running.insert(key, handle);
                } else {
                    let outcome = self.answer(&method, &params, initialized);
                    self.reply(&id, outcome);
                }
            }
            Incoming::Notification { method, params } => {
                if method != "notifications/initialized" && !*initialized {
                    self.reply(
                        &RequestId::random(),
                        Err(RpcError::invalid_request("Server is not initialized")),
                    );
                } else if method == "notifications/cancelled" {
                    let cancelled = params
                        .get("requestId")
                        .and_then(RequestId::from_value)
                        .and_then(|id| lock(&self.running).remove(&id));
                    if let Some(task) = cancelled {
                        task.abort();
                    }
                }
            }
            Incoming::Response { id, outcome } => {
                let waiting = lock(&self.pending).remove(&id);
                match waiting {
                    Some(sender) => {
                        if sender.send(outcome).is_err() {
                            LOG.debug("The question's call had already ended", &[]);
                        }
                    }
                    None => LOG.debug("Received a response for an unknown request", &[]),
                }
            }
            Incoming::Invalid { id } => {
                let id = id.unwrap_or_else(RequestId::random);
                self.reply(&id, Err(RpcError::parse("Invalid message format")));
            }
        }
    }

    /// A batch: its requests are answered in order, in one array.
    fn receive_batch(
        self: &Arc<Self>,
        items: Vec<Value>,
        initialized: &mut bool,
        tasks: &mut JoinSet<()>,
    ) {
        if items.is_empty() {
            self.reply(
                &RequestId::random(),
                Err(RpcError::invalid_request("Batch array must not be empty")),
            );
            return;
        }
        let mut requests = Vec::new();
        for item in items {
            match protocol::classify(item) {
                Incoming::Request { id, method, params } => requests.push((id, method, params)),
                message @ Incoming::Notification { .. } => {
                    self.dispatch(message, initialized, tasks)
                }
                _ => {
                    self.reply(
                        &RequestId::random(),
                        Err(RpcError::parse("Invalid message format")),
                    );
                    return;
                }
            }
        }
        let mut replies = Vec::new();
        let mut slow = Vec::new();
        for (id, method, params) in requests {
            if let Err(error) = check_initialized(&method, *initialized) {
                replies.push(protocol::response(&id, Err(error)));
            } else if matches!(method.as_str(), "tools/call" | "resources/read") {
                slow.push((id, method, params));
            } else {
                let outcome = self.answer(&method, &params, initialized);
                replies.push(protocol::response(&id, outcome));
            }
        }
        let shared = self.clone();
        tasks.spawn(async move {
            for (id, method, params) in slow {
                let outcome = shared.clone().perform(&method, params).await;
                replies.push(protocol::response(&id, outcome));
            }
            if !replies.is_empty() {
                shared.send(Value::Array(replies));
            }
        });
    }

    /// The methods answered from what the server already holds.
    fn answer(
        &self,
        method: &str,
        params: &Map<String, Value>,
        initialized: &mut bool,
    ) -> Result<Value, RpcError> {
        let paginated = params.get("cursor").is_some_and(|cursor| !cursor.is_null());
        match method {
            "initialize" => {
                if *initialized {
                    return Err(RpcError::invalid_request("Server is already initialized"));
                }
                let result = self.initialize(params);
                *initialized = true;
                Ok(result)
            }
            "ping" => Ok(json!({})),
            "tools/list" if paginated => Err(RpcError::invalid_params(
                "Trail MCP does not paginate tools/list.",
            )),
            "tools/list" => Ok(json!({ "tools": lock(&self.publication).tools() })),
            "resources/list" if paginated => Err(RpcError::invalid_params(
                "Trail MCP does not paginate resources/list.",
            )),
            "resources/list" => Ok(json!({
                "resources": self.skill_files.iter().map(resource).collect::<Vec<_>>(),
            })),
            "resources/templates/list" => Ok(json!({
                "resourceTemplates": if self.resources.is_some() { state_resources::templates() } else { json!([]) },
            })),
            _ => Err(RpcError::method_not_found(format!(
                "Unknown method: {method}"
            ))),
        }
    }

    fn initialize(&self, params: &Map<String, Value>) -> Value {
        let requested = params
            .get("protocolVersion")
            .and_then(Value::as_str)
            .unwrap_or(protocol::LATEST_PROTOCOL_VERSION);
        let name = params
            .get("clientInfo")
            .and_then(|info| info.get("name"))
            .and_then(Value::as_str)
            .unwrap_or("unknown");
        (self.options.client_named)(name);
        self.support.record(
            params
                .get("capabilities")
                .and_then(|capabilities| capabilities.get("elicitation"))
                .is_some_and(|elicitation| !elicitation.is_null()),
        );
        lock(&self.publication).client_initialized = true;
        json!({
            "protocolVersion": protocol::negotiate(requested),
            "capabilities": {
                // The skill's files are fixed for the life of the server.
                "resources": { "subscribe": false, "listChanged": false },
                // The tool list follows the toolsets: a change sends
                // `notifications/tools/list_changed`.
                "tools": { "listChanged": true },
            },
            "serverInfo": { "name": "trail", "version": self.options.version, "title": "Trail" },
            "instructions": self.instructions,
        })
    }

    async fn perform(
        self: Arc<Self>,
        method: &str,
        params: Map<String, Value>,
    ) -> Result<Value, RpcError> {
        if method == "resources/read" {
            return self.read_resource(&params).await;
        }
        let result = self.call_tool(params).await?;
        serde_json::to_value(result).map_err(|error| RpcError::internal(error.to_string()))
    }

    async fn read_resource(&self, params: &Map<String, Value>) -> Result<Value, RpcError> {
        let Some(uri) = params.get("uri").and_then(Value::as_str) else {
            return Err(RpcError::internal(
                "The data couldn’t be read because it is missing.",
            ));
        };
        if let Some(resources) = &self.resources
            && let Some(contents) = resources.read(uri).await?
        {
            return Ok(json!({ "contents": contents }));
        }
        let Some(file) = self.skill_files.iter().find(|file| file.matches(uri)) else {
            return Err(RpcError::invalid_params(format!("Unknown resource: {uri}")));
        };
        Ok(
            json!({ "contents": [{ "uri": uri, "mimeType": "text/markdown", "text": file.markdown }] }),
        )
    }

    async fn call_tool(
        self: Arc<Self>,
        mut params: Map<String, Value>,
    ) -> Result<CallToolResult, RpcError> {
        let Some(name) = params
            .get("name")
            .and_then(Value::as_str)
            .map(str::to_owned)
        else {
            return Err(RpcError::internal(
                "The data couldn’t be read because it is missing.",
            ));
        };
        let arguments = match params.remove("arguments") {
            Some(Value::Object(arguments)) => arguments,
            None | Some(Value::Null) => Map::new(),
            Some(_) => {
                return Err(RpcError::internal(
                    "The data couldn’t be read because it isn’t in the correct format.",
                ));
            }
        };
        let token = params
            .get("_meta")
            .and_then(|meta| meta.get("progressToken"))
            .filter(|token| token.is_string() || token.is_i64() || token.is_u64())
            .cloned();

        let limit = self.options.maximum_concurrent_tool_calls;
        if self
            .active_tool_calls
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |count| {
                (count < limit).then_some(count + 1)
            })
            .is_err()
        {
            return Err(RpcError::server(
                CONCURRENCY_LIMIT_ERROR_CODE,
                "Trail MCP is at its concurrent tool-call limit.",
            ));
        }
        let _slot = CallSlot(self.clone());

        let (definition, session) = {
            let publication = lock(&self.publication);
            let Some(definition) = publication.definition(&name) else {
                LOG.debug("Trail MCP rejected an unknown tool", &[]);
                return Err(RpcError::invalid_params(
                    match publication.disabled_toolset(&name) {
                        Some(toolset) => format!(
                            "Tool {name} is in the toolset '{}', which is off. {HOW_TO_ENABLE}",
                            toolset.as_str()
                        ),
                        None => format!("Unknown tool: {name}"),
                    },
                ));
            };
            (definition.clone(), publication.session())
        };

        let run = self.run(&definition, arguments);
        let outcome = SESSION_TOOLSETS
            .scope(session, async {
                match token {
                    Some(token) => {
                        let reporter = self.clone().progress_reporter(token);
                        TrailProgress::reporting(reporter, definition.tool.display_title(), run)
                            .await
                    }
                    None => run.await,
                }
            })
            .await;
        let mut result = outcome.unwrap_or_else(|error| result::failure(&error, &name));
        if let Some(notice) = self
            .client
            .as_ref()
            .and_then(|client| client.take_daemon_notice())
        {
            result.meta.get_or_insert_default().insert(
                DAEMON_NOTICE_METADATA_KEY.into(),
                json!({ "code": notice.as_str(), "message": notice.message() }),
            );
        }
        Ok(result)
    }

    fn progress_reporter(self: Arc<Self>, token: Value) -> TrailProgressReporter {
        let heartbeat = self.options.progress_heartbeat;
        TrailProgressReporter::new(heartbeat, move |update| {
            let mut params = json!({
                "progressToken": token,
                "progress": update.elapsed_seconds,
                "message": update.stage,
            });
            if let Some(total) = update.total_seconds
                && let Some(fields) = params.as_object_mut()
            {
                fields.insert("total".into(), total.into());
            }
            self.send(protocol::notification(
                "notifications/progress",
                Some(params),
            ));
            std::future::ready(())
        })
    }

    /// Runs a tool with the person in the loop: an irreversible call waits for their confirmation,
    /// and a call that named no device while several run asks them which one.
    async fn run(
        self: &Arc<Self>,
        definition: &ToolDefinition,
        arguments: Map<String, Value>,
    ) -> Result<CallToolResult, ToolFailure> {
        let human = TrailMcpHumanInput {
            support: self.support.clone(),
            elicitor: Arc::new(ClientElicitor(self.clone())),
            client: self.client.clone(),
        };
        let explicitly_confirmed = arguments.get(CONFIRM_ARGUMENT) == Some(&Value::Bool(true));
        match human.confirm(&definition.tool, arguments).await? {
            Gate::Answer(result) => Ok(result),
            Gate::Proceed {
                mut arguments,
                note,
            } => {
                // The person already said yes to an irreversible tool's own gate (or the agent
                // passed `confirm: true`): the daemon's confirmation question is the same yes, so it
                // is not asked again.
                if explicitly_confirmed || requires_confirmation(&definition.tool.name, &arguments)
                {
                    arguments.insert(CONFIRM_ARGUMENT.into(), Value::Bool(true));
                }
                perform_asking_person(definition, arguments, note, &human).await
            }
        }
    }
}

fn check_initialized(method: &str, initialized: bool) -> Result<(), RpcError> {
    // The client should not send requests other than pings before the server has responded to the
    // initialize request.
    if initialized || matches!(method, "initialize" | "ping") {
        Ok(())
    } else {
        Err(RpcError::invalid_request("Server is not initialized"))
    }
}

/// How a skill file is listed: the skill's own words for `SKILL.md`, the topic otherwise, and meant
/// for the model (`audience: assistant`).
fn resource(file: &skill::File) -> Value {
    let is_skill = file.topic().is_none();
    let topic = file.topic().unwrap_or(skill::NAME);
    json!({
        "name": if is_skill { "trail".to_owned() } else { format!("trail-{topic}") },
        "uri": file.uri(),
        "title": if is_skill { "Trail skill".to_owned() } else { format!("Trail: {topic}") },
        "description": file
            .skill_description()
            .map_or_else(|| format!("Trail skill reference for {topic}."), str::to_owned),
        "mimeType": "text/markdown",
        "size": file.markdown.len(),
        "annotations": {
            "audience": ["assistant"],
            "priority": if is_skill { json!(1) } else { json!(0.5) },
        },
    })
}

/// Runs the handler and, when the daemon needs the person, asks once for each thing: which device
/// (`device_ambiguous`) and whether to go on (`confirmation_required`). A client without elicitation
/// gets the daemon's refusal as it is, with its summary.
async fn perform_asking_person(
    definition: &ToolDefinition,
    arguments: Map<String, Value>,
    mut note: Option<String>,
    human: &TrailMcpHumanInput,
) -> Result<CallToolResult, ToolFailure> {
    let is_scenario = definition.tool.name == "run_scenario";
    let mut arguments = definition.handler.pin_arguments(arguments)?;
    let mut asked_device = false;
    let mut asked_confirmation = false;
    let confirmed = |arguments: &Map<String, Value>| {
        arguments.get(CONFIRM_ARGUMENT) == Some(&Value::Bool(true))
    };
    loop {
        let failure = match perform(definition, arguments.clone(), note.as_deref()).await {
            Ok(result) => return Ok(result),
            Err(failure) => failure,
        };
        let ToolFailure::Client(error) = &failure else {
            return Err(failure);
        };
        if error.code == TrailClientErrorCode::DeviceAmbiguous && !asked_device {
            if is_scenario && (asked_confirmation || confirmed(&arguments)) {
                return Err(failure);
            }
            asked_device = true;
            let Some(chosen) = human.choose_device(&definition.tool, &arguments).await? else {
                return Err(failure);
            };
            note = Some(joined(note, chosen.note()));
            arguments = chosen.arguments;
        } else if error.code == TrailClientErrorCode::ConfirmationRequired && !asked_confirmation {
            asked_confirmation = true;
            if is_scenario {
                if confirmed(&arguments) {
                    return Err(failure);
                }
                // The confirmation is for the device the daemon named, and only for it.
                let mut named = error
                    .details
                    .iter()
                    .filter(|detail| detail.key == "deviceId");
                match (named.next(), named.next()) {
                    (Some(id), None) if is_canonical_device_id(&id.value) => {
                        arguments.insert("deviceId".into(), id.value.clone().into());
                    }
                    _ => return Err(failure),
                }
            }
            let Some(decision) = human
                .confirm_daemon_refusal(&definition.tool, error, &arguments)
                .await?
            else {
                return Err(failure);
            };
            match decision {
                DaemonConfirmation::Confirmed {
                    arguments: confirmed_arguments,
                    note: confirmed_note,
                } => {
                    arguments = confirmed_arguments;
                    note = Some(joined(note, confirmed_note));
                }
                DaemonConfirmation::Declined(result) => return Ok(result),
            }
        } else {
            return Err(failure);
        }
    }
}

fn joined(note: Option<String>, next: String) -> String {
    match note {
        Some(note) => format!("{note} {next}"),
        None => next,
    }
}

/// Runs the handler; once the user decided something, a failure still carries that note.
async fn perform(
    definition: &ToolDefinition,
    mut arguments: Map<String, Value>,
    note: Option<&str>,
) -> Result<CallToolResult, ToolFailure> {
    // `confirm` is the client's word, not an argument of the tool: it becomes the `Trail-Confirm`
    // header of the daemon call.
    let confirmed = arguments.remove(CONFIRM_ARGUMENT) == Some(Value::Bool(true));
    match TrailCallConfirmation::confirmed(confirmed, definition.handler.call(arguments)).await {
        Ok(result) => Ok(noting(note, result)),
        Err(failure) => {
            let asks_again = matches!(
                &failure,
                ToolFailure::Client(error) if matches!(
                    error.code,
                    TrailClientErrorCode::DeviceAmbiguous | TrailClientErrorCode::ConfirmationRequired
                )
            );
            if note.is_none() || asks_again || failure == ToolFailure::Cancelled {
                return Err(failure);
            }
            Ok(noting(
                note,
                result::failure(&failure, &definition.tool.name),
            ))
        }
    }
}

/// Says what the user decided in the client: the agent saw no form and would otherwise not know why
/// the call went through. It rides in the structure (`userDecision`), which is what Claude Code
/// shows; a failure carries it in its JSON text.
fn noting(note: Option<&str>, mut result: CallToolResult) -> CallToolResult {
    let Some(note) = note else {
        return result;
    };
    if result.is_error == Some(true) {
        return result::noting_user_decision(note, result);
    }
    if let Some(Value::Object(object)) = &mut result.structured_content {
        object.insert(USER_DECISION_KEY.into(), note.into());
    }
    result
}
