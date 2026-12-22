use async_trait::async_trait;
use trail_args::{Arg, arguments};
use trail_client::{TrailCallConfirmation, TrailClientError, TrailClientErrorCode};
use trail_client_models::ClipboardContract;

use crate::environment::CommandEnvironment;
use crate::*;

pub struct ClipboardCommand;

impl ClipboardCommand {
    pub fn command() -> Command {
        Command::new("clipboard")
            .about("Read or write the device clipboard.")
            .subcommand(ClipboardCommandRead::command())
            .subcommand(ClipboardCommandWrite::command())
    }
}

arguments! {
    pub struct ClipboardCommandRead {
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
    }
}

impl ClipboardCommandRead {
    pub fn command() -> Command {
        Command::new("read").about("Read exact clipboard text.").parses::<Self>()
    }
}

arguments! {
    pub struct ClipboardCommandWrite {
        text: Option<String> = Arg::argument().help("Exact text to write. Omit only when using --stdin."),
        stdin: bool = Arg::flag().help("Read exact UTF-8 text from standard input."),
        device: Option<String> = Arg::option().help(help::DEVICE),
        json: bool = Arg::flag().help(help::JSON),
        confirmation: TrailConfirmationOptions,
    }
}

impl ClipboardCommandWrite {
    pub fn command() -> Command {
        Command::new("write").about("Write exact clipboard text from an argument or standard input.").parses::<Self>()
    }
}

#[async_trait]
impl TrailRun for ClipboardCommandRead {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = environment.read_clipboard(&selected).await?;
            output.success("clipboard.read", &result, self.json, &result.text)
        }
        .await;
        output.finish("clipboard.read", self.json, outcome)
    }
}

#[async_trait]
impl TrailRun for ClipboardCommandWrite {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let invalid = |message: &str| TrailClientError::new(TrailClientErrorCode::InvalidArgument, message);
            if self.text.is_none() != self.stdin {
                return Err(invalid("Provide either clipboard text or --stdin, but not both.").into());
            }
            let value = match &self.text {
                Some(text) => text.clone(),
                None => String::from_utf8(environment.read_standard_input()?)
                    .map_err(|_| invalid("Clipboard standard input must be valid UTF-8."))?,
            };
            ClipboardContract::validate(&value)?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let result = TrailCallConfirmation::confirmed(
                self.confirmation.confirm,
                environment.write_clipboard(&selected, &value),
            )
            .await?;
            let human = format!("Wrote {} UTF-8 bytes.", result.byte_count);
            output.success("clipboard.write", &result, self.json, &human)
        }
        .await;
        output.finish("clipboard.write", self.json, outcome)
    }
}
