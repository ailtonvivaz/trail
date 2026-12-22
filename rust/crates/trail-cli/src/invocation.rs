use std::fmt::Debug;

use async_trait::async_trait;
use trail_args::Arguments;
use trail_client::installation::TrailProductVersion;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::TrailProtocolVersion;
use trail_logging::{Area, LogValue, Logger};

use crate::environment::CommandEnvironment;

static LOG: Logger = Logger::new(Area::Cli, "command");

/// A parsed command, ready to run.
#[async_trait]
pub trait TrailRun: Debug + Send {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure>;
}

pub type Invocation = Box<dyn TrailRun>;
pub type Command = trail_args::Command<Invocation>;

/// How a command ends when it does not succeed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandFailure {
    /// Everything was already printed: only the exit code is left.
    Exit(i32),
    /// The values given cannot be used; printed with the usage line, exit code 64.
    Usage(String),
    /// Show the help of the root command.
    Help,
}

impl CommandFailure {
    pub const FAILED: Self = Self::Exit(1);
}

/// What stops the operation inside a command's error envelope.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandError {
    Client(TrailClientError),
    /// The result was already printed and says it did not succeed.
    Exit(i32),
}

impl From<TrailClientError> for CommandError {
    fn from(error: TrailClientError) -> Self {
        Self::Client(error)
    }
}

/// A failure of the client models, raised as the client's own.
pub(crate) fn client_error(source: trail_client_models::TrailClientError) -> TrailClientError {
    let code = |code: trail_client_models::TrailClientErrorCode| {
        TrailClientErrorCode::from_raw(code.as_str()).unwrap_or(TrailClientErrorCode::Internal)
    };
    let mut error = TrailClientError::new(code(source.code), source.message);
    error.retryable = source.retryable;
    error.correlation_id = source.correlation_id;
    error.details =
        source.details.into_iter().map(|detail| trail_base::TrailErrorDetail::new(detail.key, detail.value)).collect();
    error.causes = source.causes.into_iter().map(code).collect();
    error
}

impl From<trail_client_models::TrailClientError> for CommandError {
    fn from(error: trail_client_models::TrailClientError) -> Self {
        Self::Client(client_error(error))
    }
}

impl CommandError {
    /// A failure with no error of its own to show: logged, and reported as an internal one.
    pub(crate) fn unexpected(error: impl Debug) -> Self {
        LOG.debug("The command failed unexpectedly.", &[("error", LogValue::private(format!("{error:?}")))]);
        let mut failure = TrailClientError::new(TrailClientErrorCode::Internal, "The CLI operation failed.");
        failure.correlation_id = "cli".to_owned();
        failure.causes = vec![TrailClientErrorCode::Internal];
        Self::Client(failure)
    }
}

/// The environment reports a failure it can word as a client error inside the I/O error.
impl From<std::io::Error> for CommandError {
    fn from(error: std::io::Error) -> Self {
        match error.get_ref().and_then(|inner| inner.downcast_ref::<TrailClientError>()) {
            Some(failure) => Self::Client(failure.clone()),
            None => Self::unexpected(error),
        }
    }
}

pub type Operation<T = ()> = Result<T, CommandError>;

/// An operation of the environment that yields only its value.
pub type Call<T> = TrailClientResult<T>;

pub trait Parses {
    #[must_use]
    fn parses<T: Arguments + TrailRun + 'static>(self) -> Self;
}

impl Parses for Command {
    fn parses<T: Arguments + TrailRun + 'static>(self) -> Self {
        self.runs(T::declarations(), |matches| Ok(Box::new(T::from_matches(matches)?)))
    }
}

/// What `trail --version` prints.
pub(crate) fn version_text() -> String {
    let identity =
        std::env::current_exe().ok().and_then(|executable| trail_client::installation::build_identity_of(&executable));
    format!(
        "trail {} (protocol {}, build {})",
        TrailProductVersion::current(),
        TrailProtocolVersion::CURRENT,
        identity.as_deref().unwrap_or("unknown")
    )
}
