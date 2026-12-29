//! How the CLI and the MCP server find, start and talk to the daemon.
//!
//! [`TrailClient`] discovers or starts one `traild` ([`lifecycle`]), then talks to it: one method per
//! REST operation on [`DaemonWire`], with the request and response types of `trail-api`, and one
//! persistent WebSocket per channel for observations, screen streams, Session holds, logs and Network
//! events.

mod client;
mod error;
pub mod identity;
pub mod installation;
pub mod lifecycle;
pub mod observations;
pub mod stream;
pub mod wire;

mod action_batch_variables;
mod application_install_launch;
mod error_guidance;
mod error_report;
mod facade;
mod network_body_decoder;
mod network_traffic_relaunch;
mod pairing_qr_code;
mod progress;
mod text_file;
mod timing;

mod channel;
pub mod logs;
pub mod network_events;
mod screen_image;
pub mod session_hold;

pub use action_batch_variables::{TrailActionBatchStep, TrailActionBatchVariables};
pub use application_install_launch::{ApplicationInstallLaunch, ApplicationInstallLaunchResult};
pub use client::{TrailClient, TrailClientConfiguration, session_device_selector};
pub use error::{TrailClientError, TrailClientErrorCode, TrailClientResult};
pub use error_guidance::{Surface, TrailClientErrorGuidance};
pub use error_report::{Line, TrailErrorReport};
pub use facade::{
    InputOptions, NotificationAction, NotificationReceipt, Refusal, ShutdownProgress, TrailDesktopLink,
    TrailRemoteAccessAction, TrailScenarioEnvironment, device_use_failure, mapped, modeled_error,
};
pub use identity::{ClientIdentityDetector, ClientParentProcess, KnownAgent, TrailClientIdentity};
pub use lifecycle::{DaemonStatus, RunningDaemon};
pub use network_body_decoder::{NetworkBodyDecoder, NetworkDecodedBody};
pub use network_traffic_relaunch::NetworkTrafficRelaunch;
pub use observations::{
    LocationTripFollow, LocationTripObservationBridge, LocationTripOpened, ScreenGate, TrailLiveConnection,
    TrailObservationPayloadKey, TrailObservationStream, TrailObservationTopic, TrailObserved, TrailObservedReading,
};
pub use pairing_qr_code::{PhysicalDevicePairingQRCode, PhysicalDevicePairingQRCodeFailure};
pub use progress::{TrailProgress, TrailProgressReporter, TrailProgressUpdate};
pub use stream::{
    EncodedScreenChunk, ScreenPointerContact, ScreenPointerEvent, ScreenPointerPhase, ScreenStream,
    ScreenStreamBinaryCodec, ScreenStreamBinaryLimits, ScreenStreamChunkKind, ScreenStreamCloseReason,
    ScreenStreamClosed, ScreenStreamCodec, ScreenStreamCommand, ScreenStreamEpoch, ScreenStreamEvent,
    ScreenStreamEvents, ScreenStreamFormat, ScreenStreamGeometry, ScreenStreamOpened, ScreenStreamProtocol,
    ScreenStreamReady, ScreenStreamReconnect, ScreenStreamStatistics, ScreenTouch,
};
pub use text_file::TrailTextFile;
pub use timing::{Format as TimingFormat, Phase as TimingPhase, TrailClientTiming, phase_name};
pub use wire::{BinaryResponse, DaemonEndpoint, DaemonWire, TrailCallConfirmation};

pub use channel::ChannelEvents;
pub use logs::{LogFollow, LogFollowCloser};
pub use network_events::{NetworkEventStream, NetworkEventStreamCloser};
pub use screen_image::{
    DeliveredScreenImage, LinearRgbMatrix3x3, ScreenCaptureDelivery, ScreenImageFormat, ScreenImageResolution,
    VisualAccessibilityEffect, VisualAccessibilityLevel, VisualAccessibilityMode, VisualAccessibilitySimulation,
    reduced,
};
pub use session_hold::{SessionHold, SessionHoldReleaser};

trail_client_models::wire_words!(
    installation::TrailCommandLinkAction,
    screen_image::ScreenImageResolution,
    screen_image::VisualAccessibilityMode,
);
