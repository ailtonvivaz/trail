//! Screen streams, the lifecycle events of Sessions, the spawn ledger and the sources of observed
//! values, consumed the same way by every client of the daemon.

#![forbid(unsafe_code)]

mod h264;
mod observability;
mod observation;
mod single_panel_mailbox;
mod stream;

pub use h264::{H264AccessUnit, H264AnnexBConversionError, H264AnnexBConverter};
pub use observability::runtime_lifecycle_event::{
    NoopRuntimeLifecycleEventSink, RuntimeLifecycleClaimContext, RuntimeLifecycleEvent, RuntimeLifecycleEventSink,
    RuntimeLifecycleOwnerContext, RuntimeLifecycleTerminal, RuntimeLifecycleTerminalReason, RuntimeLifecycleTransition,
    RuntimeSessionLifecyclePhase,
};
pub use observability::spawn_ledger::{
    SpawnLedger, SpawnLedgerEntry, SpawnLedgerReporter, SpawnLedgerWindow, SpawnOutcome, SpawnSignature,
};
pub use observation::observation_source::{ObservationTopicClass, PollingObservationSource};
pub use single_panel_mailbox::SinglePanelStreamMailbox;
pub use stream::screen_stream::ScreenStream;
pub use stream::screen_stream_connection::{PlatformScreenStreamSubscription, ScreenStreamOutputConnection};
pub use stream::screen_stream_metrics::{
    ScreenStreamDurationHistogram, ScreenStreamDurationHistogramAccumulator, ScreenStreamProducerMetricsRecorder,
    ScreenStreamProducerStatistics, ScreenStreamSaturating, ScreenStreamSubscriberStatistics,
    ScreenStreamTransportStatistics,
};
pub use stream::screen_stream_models::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamFormat,
    ScreenStreamLimits, ScreenStreamStatistics, ScreenStreamTerminal, ScreenStreamTerminalDisposition,
};
// The epoch and the stall decision live beside the watchdog that runs them; they are part of this
// vocabulary for everyone who reads a stream.
pub use trail_runtime::{
    FrameEvidence, ProbeVerdict, ScreenStreamEpoch, ScreenStreamStallAction, ScreenStreamStallPolicy,
    ScreenStreamStallReason, ScreenStreamStallTiming,
};
