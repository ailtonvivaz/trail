//! What every tool body receives, and how a body becomes the handler of a published tool.

use std::collections::HashMap;
use std::future::Future;
use std::marker::PhantomData;
use std::sync::Arc;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use time::OffsetDateTime;
use trail_client::session_device_selector;
use trail_client_models::Timestamp;

use crate::arguments::{TrailMcpArgumentError, decode};
use crate::client::TrailMcpClient;
use crate::observation_memory::ObservationMemory;
use crate::publication::ToolHandler;
use crate::result::{CallToolResult, ToolFailure};
use crate::tool::Tool;

pub type ToolArguments = Map<String, Value>;
pub type ToolAnswer = Result<CallToolResult, ToolFailure>;

/// Reads a variable of the server's environment.
pub type Environment = Arc<dyn Fn(&str) -> Option<String> + Send + Sync>;

#[derive(Clone)]
pub struct ToolContext {
    pub client: Arc<dyn TrailMcpClient>,
    /// The device the environment of the server names (`TRAIL_DEVICE`).
    pub environment_device_id: Option<String>,
    pub observations: Arc<ObservationMemory>,
    pub environment: Environment,
}

impl ToolContext {
    pub fn new(client: Arc<dyn TrailMcpClient>, environment_device_id: Option<String>) -> Self {
        Self {
            client,
            environment_device_id,
            observations: Arc::default(),
            environment: Arc::new(|name| std::env::var(name).ok()),
        }
    }

    /// The device a call acts on: the one it names, the environment's, or the one this session uses.
    pub fn device(&self, explicit: Option<&str>) -> Result<String, ToolFailure> {
        session_device_selector(
            explicit,
            self.environment_device_id.as_deref(),
            self.client.device_session_id().as_deref(),
            "deviceId",
        )
        .map_err(|error| TrailMcpArgumentError::new(error.message).into())
    }

    /// Historical queries can span devices: an environment default binds them, and the scope stays
    /// open when neither the caller nor the environment chose a device.
    pub fn device_filter(&self, explicit: Option<&str>) -> Result<Option<String>, ToolFailure> {
        if explicit.is_none() && self.environment_device_id.is_none() {
            return Ok(None);
        }
        self.device(explicit).map(Some)
    }
}

/// The body of every published tool, by name.
pub struct Handlers {
    context: ToolContext,
    by_name: HashMap<&'static str, Arc<dyn ToolHandler>>,
}

impl Handlers {
    pub fn new(context: ToolContext) -> Self {
        Self { context, by_name: HashMap::new() }
    }

    /// The tool `name` runs `body`.
    pub fn tool<Body, Run>(&mut self, name: &'static str, body: Body)
    where
        Body: Fn(ToolContext, ToolArguments) -> Run + Send + Sync + 'static,
        Run: Future<Output = ToolAnswer> + Send + 'static,
    {
        let handler = BodyHandler { context: self.context.clone(), body, run: PhantomData };
        self.insert(name, Arc::new(handler));
    }

    /// The tool `name` runs some operations of a body that several tools share.
    pub fn split<Body, Run>(&mut self, name: &'static str, split: ToolSplit, body: Body)
    where
        Body: Fn(ToolContext, ToolArguments) -> Run + Send + Sync + 'static,
        Run: Future<Output = ToolAnswer> + Send + 'static,
    {
        self.split_pinned(name, split, Ok, body);
    }

    /// The same, for a tool whose arguments `pin` fixes once, before the person is asked anything.
    pub fn split_pinned<Body, Run>(&mut self, name: &'static str, split: ToolSplit, pin: Pin, body: Body)
    where
        Body: Fn(ToolContext, ToolArguments) -> Run + Send + Sync + 'static,
        Run: Future<Output = ToolAnswer> + Send + 'static,
    {
        let shared = Arc::new(BodyHandler { context: self.context.clone(), body, run: PhantomData });
        self.insert(name, Arc::new(SplitHandler { name, split, pin, shared }));
    }

    /// A handler of its own, for a tool that pins its arguments.
    pub fn insert(&mut self, name: &'static str, handler: Arc<dyn ToolHandler>) {
        let earlier = self.by_name.insert(name, handler);
        assert!(earlier.is_none(), "The tool {name} has two bodies.");
    }

    pub fn context(&self) -> &ToolContext {
        &self.context
    }

    /// The handler of `tool`. The catalog and the bodies are code: a tool without one is a mistake the
    /// catalog tests catch, not a condition of a running server.
    pub fn take(&mut self, tool: &Tool) -> Arc<dyn ToolHandler> {
        self.by_name.remove(tool.name.as_str()).unwrap_or_else(|| panic!("The tool {} has no body.", tool.name))
    }

    pub fn is_empty(&self) -> bool {
        self.by_name.is_empty()
    }
}

struct BodyHandler<Body, Run> {
    context: ToolContext,
    body: Body,
    run: PhantomData<fn() -> Run>,
}

#[async_trait]
impl<Body, Run> ToolHandler for BodyHandler<Body, Run>
where
    Body: Fn(ToolContext, ToolArguments) -> Run + Send + Sync + 'static,
    Run: Future<Output = ToolAnswer> + Send + 'static,
{
    async fn call(&self, arguments: ToolArguments) -> ToolAnswer {
        (self.body)(self.context.clone(), arguments).await
    }
}

/// The part of a shared body one published tool offers: `operations` are the only ones it accepts, one
/// alone may be left out of the call, and `removed` are the arguments that mean nothing to any of them.
#[derive(Debug, Clone, Copy)]
pub struct ToolSplit {
    pub discriminator: &'static str,
    pub operations: &'static [&'static str],
    pub removed: &'static [&'static str],
}

impl ToolSplit {
    pub const fn of(operations: &'static [&'static str]) -> Self {
        Self { discriminator: "operation", operations, removed: &[] }
    }

    pub const fn without(self, removed: &'static [&'static str]) -> Self {
        Self { removed, ..self }
    }

    pub const fn by(self, discriminator: &'static str) -> Self {
        Self { discriminator, ..self }
    }
}

/// What a tool does to its arguments once, before the call and every repetition of it.
pub type Pin = fn(ToolArguments) -> Result<ToolArguments, ToolFailure>;

struct SplitHandler {
    name: &'static str,
    split: ToolSplit,
    pin: Pin,
    shared: Arc<dyn ToolHandler>,
}

#[async_trait]
impl ToolHandler for SplitHandler {
    async fn call(&self, mut arguments: ToolArguments) -> ToolAnswer {
        let ToolSplit { discriminator, operations, removed } = self.split;
        // An argument this tool does not publish is unknown here, even though the shared body would
        // accept it for another operation.
        let mut extra: Vec<&str> = removed.iter().copied().filter(|key| arguments.contains_key(*key)).collect();
        extra.sort_unstable();
        if let Some(extra) = extra.first() {
            return Err(TrailMcpArgumentError::new(format!("Unknown argument: {extra}.")).into());
        }
        if let ([only], false) = (operations, arguments.contains_key(discriminator)) {
            arguments.insert(discriminator.to_owned(), Value::from(*only));
        }
        let accepted = arguments
            .get(discriminator)
            .and_then(Value::as_str)
            .is_some_and(|operation| operations.contains(&operation));
        if !accepted {
            return Err(TrailMcpArgumentError::new(format!(
                "{} {discriminator} must be one of: {}.",
                self.name,
                operations.join(", ")
            ))
            .into());
        }
        self.shared.call(arguments).await
    }

    fn pin_arguments(&self, arguments: ToolArguments) -> Result<ToolArguments, ToolFailure> {
        (self.pin)(arguments)
    }
}

/// `output` as structured content. The client's models write their dates as ISO 8601 themselves.
pub fn structured<T: Serialize>(output: &T) -> Result<Value, ToolFailure> {
    serde_json::to_value(output).map_err(|_| ToolFailure::Unexpected("EncodingError"))
}

/// A date of an output schema that declares it as a number: seconds since 2001-01-01 in UTC.
pub fn reference_seconds(at: Timestamp) -> Value {
    const REFERENCE_UNIX_SECONDS: i64 = 978_307_200;
    let seconds = (at.0 - OffsetDateTime::UNIX_EPOCH).as_seconds_f64() - REFERENCE_UNIX_SECONDS as f64;
    if seconds.fract() == 0.0 { Value::from(seconds as i64) } else { Value::from(seconds) }
}

/// A successful answer: the structure the agent reads, and one line about it.
pub fn answer<T: Serialize>(text: &str, output: &T) -> ToolAnswer {
    crate::result::success(text, structured(output)?, Vec::new())
}

/// The refusal of an argument.
pub fn refuse<T>(message: impl Into<String>) -> Result<T, ToolFailure> {
    Err(TrailMcpArgumentError::new(message).into())
}

/// A tool without arguments refuses any.
pub fn no_arguments(arguments: &ToolArguments) -> Result<(), ToolFailure> {
    Ok(crate::arguments::reject_unknown_keys(arguments, &[], None)?)
}

#[derive(Deserialize)]
struct DeviceArguments {
    #[serde(rename = "deviceId")]
    device_id: Option<String>,
}

impl ToolContext {
    /// The device of a tool whose only argument is `deviceId`.
    pub fn only_device(&self, arguments: ToolArguments) -> Result<String, ToolFailure> {
        let arguments: DeviceArguments = decode(arguments, &["deviceId"])?;
        self.device(arguments.device_id.as_deref())
    }
}

/// The operation a call names, and the arguments that operation takes. `table` lists each with its
/// arguments besides `operation`; `message` answers any other word.
pub fn operation<T: Copy>(
    arguments: &ToolArguments,
    table: &[(&str, T, &[&'static str])],
    message: &str,
) -> Result<(T, Vec<&'static str>), ToolFailure> {
    let named = arguments.get("operation").and_then(Value::as_str);
    let Some((_, operation, keys)) = table.iter().find(|(name, ..)| Some(*name) == named) else {
        return refuse(message);
    };
    let mut allowed = vec!["operation"];
    allowed.extend_from_slice(keys);
    Ok((*operation, allowed))
}

/// The value of an argument an operation cannot do without.
pub fn required<T>(value: Option<T>, field: &str) -> Result<T, ToolFailure> {
    match value {
        Some(value) => Ok(value),
        None => refuse(format!("Missing required argument: {field}.")),
    }
}
