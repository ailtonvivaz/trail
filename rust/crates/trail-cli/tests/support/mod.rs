//! A fake process for command tests: it records what a command writes and answers nothing else. A
//! suite implements the operations it expects in `DaemonEnvironment` (and any family) for its own
//! fake and gets the rest of the process from `command_environment!`.

#![allow(dead_code, reason = "each test binary uses the part of the fake its suite needs")]

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard};

pub fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

#[derive(Default)]
pub struct Harness {
    pub stdout: Mutex<String>,
    pub stderr: Mutex<String>,
    pub variables: HashMap<String, String>,
    pub current_directory: PathBuf,
    pub standard_input: Vec<u8>,
    /// The `trail` the process runs as; decides the installation channel.
    pub executable: Option<PathBuf>,
    /// Every file a command wrote: where, what, and whether it replaced an existing one.
    pub files: Mutex<Vec<(PathBuf, Vec<u8>, bool)>>,
    /// The calls the suite's operations record.
    pub calls: Mutex<Vec<String>>,
    pub client_instance_id: Mutex<Option<String>>,
    /// Stands for Ctrl-C: the command is interrupted once this is notified, and never without it.
    pub interrupt: Option<std::sync::Arc<tokio::sync::Notify>>,
    /// Whether standard error is a terminal, where progress shows.
    pub terminal: bool,
    /// The daemon coexistence notice the next result hands out.
    pub notice: Mutex<Option<trail_client::installation::Notice>>,
    /// Keeps a `--duration` from ever elapsing; by default it elapses at once.
    pub duration_never_elapses: bool,
    /// Every duration a command waited for.
    pub durations: Mutex<Vec<std::time::Duration>>,
    /// Fails every write of stream output with this error.
    pub stream_output_failure: Option<trail_client::TrailClientError>,
}

impl Harness {
    pub fn new() -> Self {
        Self {
            current_directory: PathBuf::from("/Users/dev/work"),
            client_instance_id: Mutex::new(None),
            ..Self::default()
        }
    }

    pub fn with_variable(mut self, name: &str, value: &str) -> Self {
        self.variables.insert(name.to_owned(), value.to_owned());
        self
    }

    pub fn output(&self) -> String {
        locked(&self.stdout).clone()
    }

    pub fn errors(&self) -> String {
        locked(&self.stderr).clone()
    }

    /// The one JSON document a `--json` command printed.
    pub fn json(&self) -> serde_json::Value {
        serde_json::from_str(&self.output()).unwrap()
    }

    pub fn record(&self, call: impl Into<String>) {
        locked(&self.calls).push(call.into());
    }

    pub fn calls(&self) -> Vec<String> {
        locked(&self.calls).clone()
    }
}

/// Runs one command line (without the program name) and returns the exit code.
pub async fn run(environment: &dyn trail_cli::environment::CommandEnvironment, arguments: &[&str]) -> i32 {
    trail_cli::trail_cli_main(environment, arguments.iter().map(|argument| (*argument).to_owned()).collect()).await
}

/// The command a line parses to, as its debug text, or the refusal.
pub fn parsed(arguments: &[&str]) -> Result<String, trail_args::Exit> {
    let arguments: Vec<String> = arguments.iter().map(|argument| (*argument).to_owned()).collect();
    let context = trail_args::Context { columns: 80, shell: None };
    trail_args::parse(&trail_cli::TrailCommand::command(), &arguments, &context)
        .map(|invocation| format!("{invocation:?}"))
}

/// The process part of `CommandEnvironment` for a fake that holds a `harness: Harness`. The fake
/// answers every family itself: the ones its suite leaves alone come from `unused_families!`.
#[allow(unused_macros)] // Not every test binary has a fake.
macro_rules! command_environment {
    ($fake:ty) => {
        #[async_trait::async_trait]
        impl trail_cli::environment::CommandEnvironment for $fake {
            fn variable(&self, name: &str) -> Option<String> {
                self.harness.variables.get(name).cloned()
            }

            fn client_instance_id(&self) -> Option<String> {
                support::locked(&self.harness.client_instance_id).clone()
            }

            fn applications(&self) -> &dyn trail_cli::environment::ApplicationEnvironment {
                self
            }

            fn location(&self) -> &dyn trail_cli::environment::LocationEnvironment {
                self
            }

            fn network(&self) -> &dyn trail_cli::environment::NetworkEnvironment {
                self
            }

            fn observe(&self) -> &dyn trail_cli::environment::ObservationEnvironment {
                self
            }

            fn screen_reader(&self) -> &dyn trail_cli::environment::ScreenReaderEnvironment {
                self
            }

            fn regional(&self) -> &dyn trail_cli::environment::RegionalEnvironment {
                self
            }

            fn pairing(&self) -> &dyn trail_cli::environment::DevicePairingEnvironment {
                self
            }

            fn scenario(&self) -> &dyn trail_cli::environment::ScenarioEnvironment {
                self
            }

            fn batch(&self) -> &dyn trail_cli::environment::BatchEnvironment {
                self
            }

            fn update(&self) -> &dyn trail_cli::environment::UpdateEnvironment {
                self
            }

            fn current_directory(&self) -> std::path::PathBuf {
                self.harness.current_directory.clone()
            }

            fn read_standard_input(&self) -> std::io::Result<Vec<u8>> {
                Ok(self.harness.standard_input.clone())
            }

            fn write_file(&self, data: &[u8], destination: &std::path::Path, overwrite: bool) -> std::io::Result<()> {
                let written = (destination.to_path_buf(), data.to_vec(), overwrite);
                support::locked(&self.harness.files).push(written);
                Ok(())
            }

            async fn wait_for_interrupt(&self) {
                match &self.harness.interrupt {
                    Some(interrupt) => interrupt.notified().await,
                    None => std::future::pending().await,
                }
            }

            async fn wait_for_duration(&self, duration: std::time::Duration) -> trail_client::TrailClientResult<()> {
                support::locked(&self.harness.durations).push(duration);
                if self.harness.duration_never_elapses {
                    std::future::pending::<()>().await;
                }
                Ok(())
            }

            fn write_stream_output(&self, text: &str) -> std::io::Result<()> {
                if let Some(failure) = &self.harness.stream_output_failure {
                    return Err(std::io::Error::other(failure.clone()));
                }
                support::locked(&self.harness.stdout).push_str(text);
                Ok(())
            }

            fn write_standard_output(&self, text: &str) {
                support::locked(&self.harness.stdout).push_str(text);
            }

            fn write_standard_error(&self, text: &str) {
                support::locked(&self.harness.stderr).push_str(text);
            }

            fn standard_error_is_tty(&self) -> bool {
                self.harness.terminal
            }

            fn take_daemon_notice(&self) -> Option<trail_client::installation::Notice> {
                support::locked(&self.harness.notice).take()
            }

            fn command_link(&self) -> trail_client::installation::TrailCommandLink {
                trail_client::installation::TrailCommandLink::new(
                    "/Users/dev",
                    self.harness.variables.clone(),
                    false,
                    self.harness.executable.as_deref(),
                )
            }
        }
    };
}

/// Implements the named families with no operation: each answers that it is unconfigured.
#[allow(unused_macros)] // Not every test binary has a fake.
macro_rules! unused_families {
    ($fake:ty: $($family:ident),+ $(,)?) => {
        $(impl trail_cli::environment::$family for $fake {})+
    };
}

/// `path` with this system's separators, as a command hands it on.
pub fn host_path(path: &str) -> String {
    path.replace('/', std::path::MAIN_SEPARATOR_STR)
}
