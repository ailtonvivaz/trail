//! The Runner's microphone, through the Session.

use std::sync::Arc;

use async_trait::async_trait;
use trail_android::{AndroidMicrophoneChannel, AndroidMicrophoneConnection, AndroidRunnerMicrophoneChannel};
use trail_android_runner::AndroidRunnerMicrophone;
use trail_base::TrailResult;

use super::AndroidEmulatorSessionConnection;

#[async_trait]
impl AndroidMicrophoneConnection for AndroidEmulatorSessionConnection {
    /// The ready Runner's microphone. The channel outlives this admitted call on purpose: a source
    /// stays selected after the command that chose it, and the channel fails on its own once this
    /// Runner generation closes.
    async fn microphone_channel(&self) -> TrailResult<Arc<dyn AndroidMicrophoneChannel>> {
        let _admission = self.admit_operation()?;
        let runner = self.runner_tool::<dyn AndroidRunnerMicrophone>("microphone")?;
        Ok(Arc::new(AndroidRunnerMicrophoneChannel::new(runner)))
    }
}
