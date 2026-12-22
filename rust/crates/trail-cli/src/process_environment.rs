//! The environment of a real process: its terminal, files and variables. The operations that go to
//! the daemon are not connected yet, and each one says so when a command reaches it.

use std::io::{IsTerminal, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use trail_cli::environment::{
    ApplicationEnvironment,
    LocationEnvironment,
    NetworkEnvironment,
    ObservationEnvironment,
    ScreenReaderEnvironment,
    RegionalEnvironment,
    DevicePairingEnvironment,
    ScenarioEnvironment,
    BatchEnvironment,
    UpdateEnvironment,
    DaemonEnvironment, CommandEnvironment,
};
use trail_client::TrailClientResult;
use trail_client::installation::{Notice, TrailCommandLink};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Cli, "process");

pub struct ProcessEnvironment;

impl DaemonEnvironment for ProcessEnvironment {}

impl ApplicationEnvironment for ProcessEnvironment {}

impl LocationEnvironment for ProcessEnvironment {}

impl NetworkEnvironment for ProcessEnvironment {}

impl ObservationEnvironment for ProcessEnvironment {}

impl ScreenReaderEnvironment for ProcessEnvironment {}

impl RegionalEnvironment for ProcessEnvironment {}

impl DevicePairingEnvironment for ProcessEnvironment {}

impl ScenarioEnvironment for ProcessEnvironment {}

impl BatchEnvironment for ProcessEnvironment {}

impl UpdateEnvironment for ProcessEnvironment {}

#[async_trait]
impl CommandEnvironment for ProcessEnvironment {
    fn variable(&self, name: &str) -> Option<String> {
        std::env::var(name).ok()
    }

    fn client_instance_id(&self) -> Option<String> {
        None
    }

    fn applications(&self) -> &dyn ApplicationEnvironment {
        self
    }
    fn location(&self) -> &dyn LocationEnvironment {
        self
    }
    fn network(&self) -> &dyn NetworkEnvironment {
        self
    }
    fn observe(&self) -> &dyn ObservationEnvironment {
        self
    }
    fn screen_reader(&self) -> &dyn ScreenReaderEnvironment {
        self
    }
    fn regional(&self) -> &dyn RegionalEnvironment {
        self
    }
    fn pairing(&self) -> &dyn DevicePairingEnvironment {
        self
    }
    fn scenario(&self) -> &dyn ScenarioEnvironment {
        self
    }
    fn batch(&self) -> &dyn BatchEnvironment {
        self
    }
    fn update(&self) -> &dyn UpdateEnvironment {
        self
    }

    fn current_directory(&self) -> PathBuf {
        std::env::current_dir().unwrap_or_default()
    }

    fn read_standard_input(&self) -> std::io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        std::io::stdin().lock().read_to_end(&mut bytes)?;
        Ok(bytes)
    }

    fn write_file(&self, data: &[u8], destination: &Path, overwrite: bool) -> std::io::Result<()> {
        let mut options = std::fs::OpenOptions::new();
        if overwrite {
            options.write(true).create(true).truncate(true);
        } else {
            options.write(true).create_new(true);
        }
        options.open(destination)?.write_all(data)
    }

    async fn wait_for_interrupt(&self) {
        trail_cli::interrupted().await;
    }

    async fn wait_for_duration(&self, duration: Duration) -> TrailClientResult<()> {
        tokio::time::sleep(duration).await;
        Ok(())
    }

    fn write_stream_output(&self, text: &str) -> std::io::Result<()> {
        let mut output = std::io::stdout().lock();
        output.write_all(text.as_bytes())?;
        output.flush()
    }

    fn write_standard_output(&self, text: &str) {
        if let Err(error) = self.write_stream_output(text) {
            LOG.debug("Standard output could not be written.", &[("error", LogValue::private(error))]);
        }
    }

    fn write_standard_error(&self, text: &str) {
        if let Err(error) = std::io::stderr().lock().write_all(text.as_bytes()) {
            LOG.debug("Standard error could not be written.", &[("error", LogValue::private(error))]);
        }
    }

    fn standard_error_is_tty(&self) -> bool {
        std::io::stderr().is_terminal()
    }

    fn take_daemon_notice(&self) -> Option<Notice> {
        None
    }

    fn command_link(&self) -> TrailCommandLink {
        TrailCommandLink::current()
    }
}
