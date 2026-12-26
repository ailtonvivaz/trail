use std::path::{Path, PathBuf};
use std::time::Duration;

use async_trait::async_trait;
use trail_client::TrailClientResult;
use trail_client::installation::{Notice, TrailCommandLink};

use super::{
    ApplicationEnvironment, BatchEnvironment, DaemonEnvironment, DevicePairingEnvironment, LocationEnvironment,
    NetworkEnvironment, ObservationEnvironment, RegionalEnvironment, ScenarioEnvironment, ScreenReaderEnvironment,
    UpdateEnvironment,
};

/// The process a command runs in, and the families of operations it can reach.
#[async_trait]
pub trait CommandEnvironment: DaemonEnvironment {
    /// An environment variable of the process.
    fn variable(&self, name: &str) -> Option<String>;
    /// Who this process says it is to the daemon.
    fn client_instance_id(&self) -> Option<String>;

    fn applications(&self) -> &dyn ApplicationEnvironment;
    fn location(&self) -> &dyn LocationEnvironment;
    fn network(&self) -> &dyn NetworkEnvironment;
    fn observe(&self) -> &dyn ObservationEnvironment;
    fn screen_reader(&self) -> &dyn ScreenReaderEnvironment;
    fn regional(&self) -> &dyn RegionalEnvironment;
    fn pairing(&self) -> &dyn DevicePairingEnvironment;
    fn scenario(&self) -> &dyn ScenarioEnvironment;
    fn batch(&self) -> &dyn BatchEnvironment;
    fn update(&self) -> &dyn UpdateEnvironment;

    fn current_directory(&self) -> PathBuf;
    fn read_standard_input(&self) -> std::io::Result<Vec<u8>>;
    fn write_file(&self, data: &[u8], destination: &Path, overwrite: bool) -> std::io::Result<()>;
    /// Returns when the person asks the command to stop.
    async fn wait_for_interrupt(&self);
    async fn wait_for_duration(&self, duration: Duration) -> TrailClientResult<()>;
    /// Writes to standard output and fails when the reader is gone, so a stream can end.
    fn write_stream_output(&self, text: &str) -> std::io::Result<()>;
    fn write_standard_output(&self, text: &str);
    fn write_standard_error(&self, text: &str);
    fn standard_error_is_tty(&self) -> bool;
    fn take_daemon_notice(&self) -> Option<Notice>;
    fn command_link(&self) -> TrailCommandLink;
}
