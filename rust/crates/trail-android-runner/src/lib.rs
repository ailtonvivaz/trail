//! The host side of the Trail Runner: the instrumentation app Trail installs on an Android device
//! to read the screen and act on elements.

#![forbid(unsafe_code)]

mod artifact;
mod artifact_digest;
mod artifact_materializer;
mod canonical_json;
mod connection;
mod error;
mod forward;
mod generation_state;
mod installer;
mod journal_timebase;
mod launch_error;
mod launcher;
mod memoized_task;
mod process;
mod process_supervisor;
mod protocol;
mod request_gate;
mod session_cleanup;
mod session_opener;
mod single_display;
mod socket;
mod source_freshness;
mod timeout;
mod transport;

pub use trail_android::{
    AndroidAPKPackageIdentifier, AndroidAPKReadError, AndroidBinaryManifest, AndroidBinaryManifestFacts,
    AndroidDeviceUser, AndroidDeviceUserResolver, AndroidRunnerMicrophone, AndroidRunnerMicrophoneResult,
    AndroidRunnerMicrophoneState, AndroidShell, AndroidShellCommand, AndroidShellWord,
};

pub use artifact::{
    ANDROID_RUNNER_PROTOCOL_MAJOR, ANDROID_RUNNER_PROTOCOL_MINOR, AndroidRunnerArtifact, AndroidRunnerArtifactError,
    AndroidRunnerArtifactIdentities, AndroidRunnerArtifactInputs, AndroidRunnerArtifactManifest,
    AndroidRunnerArtifactSource, AndroidRunnerArtifactSourceKind,
};
pub use artifact_digest::AndroidRunnerArtifactDigest;
pub use artifact_materializer::{AndroidRunnerArtifactMaterializer, AndroidRunnerArtifactMaterializing};
pub use connection::{
    AndroidRunnerConnection, AndroidRunnerConnectionOptions, AndroidRunnerOutputConnection,
    AndroidRunnerPushConnection, AndroidRunnerRecoverableConnection, AndroidRunnerSessionCapabilityConnection,
    DEFAULT_LATE_RESPONSE_DRAIN,
};
pub use error::AndroidRunnerError;
pub use forward::{AndroidRunnerADBForwardController, AndroidRunnerForwardControlling, AndroidRunnerForwardLease};
pub use generation_state::{AndroidRunnerGenerationState, AndroidRunnerRecovery, AndroidRunnerTeardown};
pub use installer::{
    AndroidRunnerInstallOutcome, AndroidRunnerInstallReceipt, AndroidRunnerInstallTarget, AndroidRunnerInstaller,
    AndroidRunnerInstallerError, AndroidRunnerInstalling,
};
pub use launch_error::AndroidRunnerLaunchError;
pub use launcher::{
    AndroidRunnerLaunchContext, AndroidRunnerLauncher, AndroidRunnerLauncherParts, AndroidRunnerTargetConfirmation,
    AndroidRunnerUserStorageState,
};
pub use process::{
    AndroidRunnerLaunchRequest, AndroidRunnerLaunchRequestInit, AndroidRunnerProcessError,
    AndroidRunnerProcessExecuting, AndroidRunnerProcessResult, AndroidRunnerRunningProcess,
    AndroidSubprocessRunnerProcessExecutor,
};
pub use process_supervisor::{
    AndroidRunnerAbsenceReport, AndroidRunnerExitReason, AndroidRunnerInstrumentationOutcome,
    AndroidRunnerProcessSupervisor,
};
pub use protocol::*;
pub use request_gate::AndroidRunnerRequestGateError;
pub use session_cleanup::AndroidRunnerSessionCleanup;
pub use session_opener::{AndroidRunnerSessionOpenRequest, AndroidRunnerSessionOpener, AndroidRunnerSessionOpening};
pub use single_display::AndroidSingleDisplay;
pub use socket::{AndroidRunnerSocket, AndroidRunnerSocketConnecting, TcpAndroidRunnerSocketConnector};
pub use source_freshness::{AndroidRunnerSourceFreshness, AndroidRunnerSourceInput, AndroidRunnerStaleInput};
pub use timeout::{android_runner_deadline, with_android_runner_timeout};
pub use transport::{AndroidRunnerTransport, AndroidRunnerTransportError, AndroidRunnerTransportOpenError};
