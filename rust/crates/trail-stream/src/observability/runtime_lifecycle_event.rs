//! Redaction-safe records of what a Session's lifecycle authority did.

use trail_base::{DeviceId, TrailErrorCode};
use trail_runtime::{SessionClaimKind, SessionClientKind};

/// A stable Session state used by lifecycle instrumentation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RuntimeSessionLifecyclePhase {
    Vacant,
    Creating,
    Ready,
    Retiring,
    Quarantined,
    Closed,
}

impl RuntimeSessionLifecyclePhase {
    pub const ALL: [Self; 6] = [
        Self::Vacant,
        Self::Creating,
        Self::Ready,
        Self::Retiring,
        Self::Quarantined,
        Self::Closed,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Vacant => "vacant",
            Self::Creating => "creating",
            Self::Ready => "ready",
            Self::Retiring => "retiring",
            Self::Quarantined => "quarantined",
            Self::Closed => "closed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }
}

/// A lifecycle change with a closed vocabulary. Arbitrary labels never cross the logging boundary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RuntimeLifecycleTransition {
    Session {
        from: RuntimeSessionLifecyclePhase,
        to: RuntimeSessionLifecyclePhase,
    },
    LeaseAcquired,
    LeaseReleased,
    LeaseReleaseStale,
    ClaimAcquired,
    ClaimReleased,
    QuarantineRecoveryStarted,
    QuarantineRecoveryFinished,
}

impl RuntimeLifecycleTransition {
    pub fn name(&self) -> String {
        match self {
            Self::Session { from, to } => {
                format!("session.{}_to_{}", from.as_str(), to.as_str())
            }
            Self::LeaseAcquired => "lease.acquired".to_owned(),
            Self::LeaseReleased => "lease.released".to_owned(),
            Self::LeaseReleaseStale => "lease.release_stale".to_owned(),
            Self::ClaimAcquired => "claim.acquired".to_owned(),
            Self::ClaimReleased => "claim.released".to_owned(),
            Self::QuarantineRecoveryStarted => "quarantine.recovery_started".to_owned(),
            Self::QuarantineRecoveryFinished => "quarantine.recovery_finished".to_owned(),
        }
    }
}

/// Why a lifecycle operation reached its terminal outcome.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum RuntimeLifecycleTerminalReason {
    SetupCompleted,
    SetupFailed,
    LeaseAcquired,
    LeaseReleased,
    StaleRelease,
    ClaimAcquired,
    ClaimReleased,
    Cancelled,
    IdleRetentionExpired,
    DaemonShutdown,
    DeviceTransition,
    Invalidated,
    DeviceChanged,
    RunnerUnavailable,
    CleanupProven,
    CleanupUncertain,
    RecoveryProven,
    RecoveryFailed,
}

impl RuntimeLifecycleTerminalReason {
    pub const ALL: [Self; 18] = [
        Self::SetupCompleted,
        Self::SetupFailed,
        Self::LeaseAcquired,
        Self::LeaseReleased,
        Self::StaleRelease,
        Self::ClaimAcquired,
        Self::ClaimReleased,
        Self::Cancelled,
        Self::IdleRetentionExpired,
        Self::DaemonShutdown,
        Self::DeviceTransition,
        Self::Invalidated,
        Self::DeviceChanged,
        Self::RunnerUnavailable,
        Self::CleanupProven,
        Self::CleanupUncertain,
        Self::RecoveryProven,
        Self::RecoveryFailed,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::SetupCompleted => "setupCompleted",
            Self::SetupFailed => "setupFailed",
            Self::LeaseAcquired => "leaseAcquired",
            Self::LeaseReleased => "leaseReleased",
            Self::StaleRelease => "staleRelease",
            Self::ClaimAcquired => "claimAcquired",
            Self::ClaimReleased => "claimReleased",
            Self::Cancelled => "cancelled",
            Self::IdleRetentionExpired => "idleRetentionExpired",
            Self::DaemonShutdown => "daemonShutdown",
            Self::DeviceTransition => "deviceTransition",
            Self::Invalidated => "invalidated",
            Self::DeviceChanged => "deviceChanged",
            Self::RunnerUnavailable => "runnerUnavailable",
            Self::CleanupProven => "cleanupProven",
            Self::CleanupUncertain => "cleanupUncertain",
            Self::RecoveryProven => "recoveryProven",
            Self::RecoveryFailed => "recoveryFailed",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|v| v.as_str() == raw)
    }

    /// Whether a Session retired for this reason can be followed by another on the same device, so
    /// a video it was recording is worth holding open. Not when somebody is stopping the device or
    /// Trail.
    pub fn leaves_device_to_continue(self) -> bool {
        matches!(
            self,
            Self::RunnerUnavailable | Self::DeviceChanged | Self::Invalidated
        )
    }
}

/// The safe owner subset allowed in lifecycle events.
///
/// The client instance id and the caller-provided operation are deliberately excluded because they
/// can contain arbitrary user-controlled content.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLifecycleOwnerContext {
    pub owner_id: String,
    pub client_kind: SessionClientKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLifecycleClaimContext {
    pub claim_id: String,
    pub kind: SessionClaimKind,
}

/// A terminal result containing codes only. Error messages and details are intentionally absent.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLifecycleTerminal {
    pub reason: RuntimeLifecycleTerminalReason,
    pub error_code: Option<TrailErrorCode>,
    pub cause_codes: Vec<TrailErrorCode>,
    pub resource_absence_proven: Option<bool>,
}

impl RuntimeLifecycleTerminal {
    pub fn new(reason: RuntimeLifecycleTerminalReason) -> Self {
        Self {
            reason,
            error_code: None,
            cause_codes: Vec::new(),
            resource_absence_proven: None,
        }
    }
}

/// A redaction-safe, structured record emitted by the Runtime lifecycle authority.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RuntimeLifecycleEvent {
    pub timestamp_monotonic_nanoseconds: u64,
    pub duration_nanoseconds: Option<u64>,
    pub daemon_boot_id: String,
    pub device_id: DeviceId,
    pub session_id: Option<String>,
    pub generation: Option<u64>,
    pub correlation_id: String,
    pub owner: Option<RuntimeLifecycleOwnerContext>,
    pub lease_id: Option<String>,
    pub claim: Option<RuntimeLifecycleClaimContext>,
    pub transition: RuntimeLifecycleTransition,
    pub terminal: Option<RuntimeLifecycleTerminal>,
}

/// Synchronous by design: a Session never suspends or releases its state while recording.
/// Implementations must be nonblocking and safe for calls from independent device sessions.
pub trait RuntimeLifecycleEventSink: Send + Sync {
    fn record(&self, event: RuntimeLifecycleEvent);
}

#[derive(Debug, Clone, Copy, Default)]
pub struct NoopRuntimeLifecycleEventSink;

impl RuntimeLifecycleEventSink for NoopRuntimeLifecycleEventSink {
    fn record(&self, _event: RuntimeLifecycleEvent) {}
}
