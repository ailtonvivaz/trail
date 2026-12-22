//! Host commands behind a trait object.

use std::time::Duration;

use async_trait::async_trait;
use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner};

/// A [`CommandRunner`] that can be held as `Arc<dyn HostCommands>`.
#[async_trait]
pub trait HostCommands: Send + Sync {
    async fn execute(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError>;
}

#[async_trait]
impl<T: CommandRunner> HostCommands for T {
    async fn execute(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        self.run(command, timeout).await
    }
}
