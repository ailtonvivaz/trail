//! Scenario files: checking one, running it and reading the Run.

use std::collections::BTreeMap;
use std::io::{self, Write};

use tokio::time::Instant;
use trail_api as api;
use trail_base::TrailErrorCode;
use trail_client_models::{
    TrailScenarioEvidence, TrailScenarioRunResult, TrailScenarioRunSelector, TrailScenarioRunStart,
    TrailScenarioValidation, TrailScenarioVariable,
};

use super::{invalid_argument, mapped, send};
use crate::observations::{TrailObservationTopic, TrailObserved};
use crate::{TrailClient, TrailClientError, TrailClientResult};

/// The values a surface sends for a Scenario's declared variables.
pub struct TrailScenarioEnvironment;

impl TrailScenarioEnvironment {
    /// `explicit` wins, then the env file, then the process environment. A name the file does not
    /// declare is sent only when given explicitly, so the daemon refuses it by name.
    pub fn gather(
        variables: &[TrailScenarioVariable],
        explicit: &BTreeMap<String, String>,
        env_file_contents: Option<&str>,
        process: &BTreeMap<String, String>,
    ) -> TrailClientResult<BTreeMap<String, String>> {
        let file = env_file_contents.map(Self::parse_env_file).transpose()?.unwrap_or_default();
        let mut values = explicit.clone();
        for variable in variables {
            if let Some(value) = file.get(&variable.name).or_else(|| process.get(&variable.name)) {
                values.entry(variable.name.clone()).or_insert_with(|| value.clone());
            }
        }
        Ok(values)
    }

    /// `NAME=value` per line; blank lines and `#` comments skipped; `export ` and one pair of
    /// matching quotes around the value removed.
    pub fn parse_env_file(contents: &str) -> TrailClientResult<BTreeMap<String, String>> {
        let blank = |c: char| c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{b}' | '\u{c}' | '\u{85}');
        let mut values = BTreeMap::new();
        for (number, raw_line) in contents.split('\n').enumerate() {
            let mut line = raw_line.trim_matches(blank);
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            line = line.strip_prefix("export ").unwrap_or(line);
            let Some((name, value)) = line.split_once('=') else {
                return Err(invalid_argument(format!("Env file line {} is not NAME=value.", number + 1)));
            };
            let quoted = ['"', '\''].iter().find_map(|&quote| value.strip_prefix(quote)?.strip_suffix(quote));
            values.insert(name.trim_matches(blank).to_owned(), quoted.unwrap_or(value).to_owned());
        }
        Ok(values)
    }

    /// `NAME=value` from a flag.
    pub fn parse_assignment(text: &str) -> TrailClientResult<(String, String)> {
        match text.split_once('=') {
            Some((name, value)) if !name.is_empty() => Ok((name.to_owned(), value.to_owned())),
            _ => Err(invalid_argument(format!("Expected NAME=value, found \"{text}\"."))),
        }
    }
}

impl TrailClient {
    pub async fn validate_scenario(&self, source: &str, file_name: &str) -> TrailClientResult<TrailScenarioValidation> {
        let request = api::ScenarioValidationRequest { source: source.to_owned(), file_name: file_name.to_owned() };
        mapped(send!(self, validate_scenario, request))
    }

    /// Starting a Run is not idempotent: it is never replayed on a refreshed endpoint.
    pub async fn start_scenario_run(
        &self,
        device_id: &str,
        source: &str,
        file_name: &str,
        environment: &BTreeMap<String, String>,
        evidence: TrailScenarioEvidence,
    ) -> TrailClientResult<TrailScenarioRunStart> {
        let state = self.ensure_daemon_state().await?;
        let current = api::ProtocolVersion::CURRENT;
        if state.registry.protocol_version != current || state.endpoint.protocol_version != current {
            return Err(TrailClientError::new(
                TrailErrorCode::ProtocolMismatch,
                "Update the daemon before running a Scenario.",
            ));
        }
        let wire = self.wire(state.endpoint.naming(self.client_name()));
        let request = api::ScenarioRunStartRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            source: source.to_owned(),
            file_name: file_name.to_owned(),
            env: environment.clone(),
            evidence: Some(match evidence {
                TrailScenarioEvidence::Failure => api::ScenarioEvidenceMode::Failure,
                TrailScenarioEvidence::All => api::ScenarioEvidenceMode::All,
            }),
        };
        mapped(wire.start_scenario_run(&request).await?)
    }

    pub async fn read_scenario_run(
        &self,
        selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        mapped(send!(self, read_scenario_run, run_query(selector)))
    }

    pub async fn cancel_scenario_run(
        &self,
        selector: &TrailScenarioRunSelector,
    ) -> TrailClientResult<TrailScenarioRunResult> {
        mapped(send!(self, cancel_scenario_run, run_query(selector)))
    }

    /// The Scenario file's JSON Schema, indented and with sorted keys.
    pub async fn scenario_schema(&self) -> TrailClientResult<Vec<u8>> {
        let schema = send!(self, get_scenario_schema);
        let mut out = Vec::new();
        let mut serializer = serde_json::Serializer::with_formatter(&mut out, SchemaLayout::default());
        serde::Serialize::serialize(&schema, &mut serializer).map_err(|_| {
            TrailClientError::new(TrailErrorCode::Internal, "The Scenario schema could not be encoded.")
        })?;
        Ok(out)
    }

    /// Follows a Run until it finishes or the deadline passes, and answers where it got to.
    pub async fn follow_scenario_run(
        &self,
        device_id: &str,
        run_id: &str,
        deadline: Option<Instant>,
        progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        let selector = TrailScenarioRunSelector::Run(run_id.to_owned());
        let initial = self.read_scenario_run(&selector).await?;
        if initial.run.is_finished() {
            return Ok(initial);
        }
        let follow = self.follow_from(device_id, &selector, initial, progress);
        match deadline {
            None => follow.await,
            Some(deadline) => match tokio::time::timeout_at(deadline, follow).await {
                Ok(result) => result,
                Err(_) => self.read_scenario_run(&selector).await,
            },
        }
    }

    async fn follow_from(
        &self,
        device_id: &str,
        selector: &TrailScenarioRunSelector,
        initial: TrailScenarioRunResult,
        progress: &(dyn Fn(TrailScenarioRunResult) + Send + Sync),
    ) -> TrailClientResult<TrailScenarioRunResult> {
        let mut current = initial.clone();
        let mut updates = self.observe(TrailObservationTopic::<api::ScenarioRunResponse>::scenario_run(device_id));
        while let Some(observed) = updates.next().await {
            let TrailObserved::Value { value, .. } = observed? else {
                continue;
            };
            // The topic leaves out where the Run is written; the answer to the read has it.
            let mut result: TrailScenarioRunResult = mapped(value)?;
            result.run_directory = initial.run_directory.clone();
            if result.run.id != initial.run.id {
                // Another Run took the device's topic: ours may have ended unseen.
                let stored = self.read_scenario_run(selector).await?;
                if stored.run.is_finished() {
                    return Ok(stored);
                }
                continue;
            }
            if result == current {
                continue;
            }
            current = result.clone();
            let finished = result.run.is_finished();
            progress(result.clone());
            if finished {
                return Ok(result);
            }
        }
        // The subscription ended for good: the stored Run says where it got to.
        self.read_scenario_run(selector).await
    }
}

fn run_query(selector: &TrailScenarioRunSelector) -> api::ScenarioRunQueryRequest {
    api::ScenarioRunQueryRequest {
        run_id: selector.run_id().map(str::to_owned),
        device_id: selector.device_id().map(str::to_owned),
    }
}

/// Two-space indentation with `"key" : value`, and an empty container spread over a blank line.
#[derive(Default)]
struct SchemaLayout {
    depth: usize,
    has_value: bool,
}

impl SchemaLayout {
    fn line<W: ?Sized + Write>(&self, writer: &mut W) -> io::Result<()> {
        writer.write_all(b"\n")?;
        (0..self.depth).try_for_each(|_| writer.write_all(b"  "))
    }

    fn open<W: ?Sized + Write>(&mut self, writer: &mut W, bracket: &[u8]) -> io::Result<()> {
        self.depth += 1;
        self.has_value = false;
        writer.write_all(bracket)
    }

    fn close<W: ?Sized + Write>(&mut self, writer: &mut W, bracket: &[u8]) -> io::Result<()> {
        self.depth -= 1;
        if !self.has_value {
            writer.write_all(b"\n")?;
        }
        self.line(writer)?;
        self.has_value = true;
        writer.write_all(bracket)
    }

    fn item<W: ?Sized + Write>(&mut self, writer: &mut W, first: bool) -> io::Result<()> {
        if !first {
            writer.write_all(b",")?;
        }
        self.line(writer)
    }
}

impl serde_json::ser::Formatter for SchemaLayout {
    fn begin_array<W: ?Sized + Write>(&mut self, writer: &mut W) -> io::Result<()> {
        self.open(writer, b"[")
    }

    fn end_array<W: ?Sized + Write>(&mut self, writer: &mut W) -> io::Result<()> {
        self.close(writer, b"]")
    }

    fn begin_array_value<W: ?Sized + Write>(&mut self, writer: &mut W, first: bool) -> io::Result<()> {
        self.item(writer, first)
    }

    fn end_array_value<W: ?Sized + Write>(&mut self, _writer: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }

    fn begin_object<W: ?Sized + Write>(&mut self, writer: &mut W) -> io::Result<()> {
        self.open(writer, b"{")
    }

    fn end_object<W: ?Sized + Write>(&mut self, writer: &mut W) -> io::Result<()> {
        self.close(writer, b"}")
    }

    fn begin_object_key<W: ?Sized + Write>(&mut self, writer: &mut W, first: bool) -> io::Result<()> {
        self.item(writer, first)
    }

    fn begin_object_value<W: ?Sized + Write>(&mut self, writer: &mut W) -> io::Result<()> {
        writer.write_all(b" : ")
    }

    fn end_object_value<W: ?Sized + Write>(&mut self, _writer: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }
}
