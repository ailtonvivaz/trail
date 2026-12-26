//! The one way a physical device's Tool provider borrows the Session's platform connection.
//!
//! What a failure of a borrow does to the Session is decided from the error that LEAVES the borrow:
//! a service failure that was not translated would retire the Session, while a `TrailError` marked
//! generation intact (what `IosDeviceFailureContainment` produces for everything but a lost tunnel)
//! lets it go on. Translating after the borrow is too late, so the translation runs inside it.

use std::future::Future;
use std::sync::Arc;

use trail_base::{DeviceId, TrailError, TrailResult};
use trail_device::PhysicalDeviceDiagnostic;
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceFailureContainment, IosDeviceFailureContext, IosDeviceServiceFailure,
};
use trail_logging::{Area, LogValue, Logger};
use trail_session::{DeviceSessionAccess, PassiveSessionAccess};
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use crate::IosDeviceLogsErrors;

/// The logs of the physical device's tools, one per topic.
pub struct IosDeviceToolsLog;

impl IosDeviceToolsLog {
    pub const LOGS: Logger = Logger::new(Area::Ios, "device-logs");
    pub const CRASHES: Logger = Logger::new(Area::Ios, "device-crashes");
    pub const STATE: Logger = Logger::new(Area::Ios, "device-state");
    pub const REACT_NATIVE: Logger = Logger::new(Area::Ios, "device-react-native");
}

/// What the body of a borrow fails with: the device's own failure, or an error already told.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IosDeviceCallError {
    Service(IosDeviceServiceFailure),
    Trail(TrailError),
}

impl From<IosDeviceServiceFailure> for IosDeviceCallError {
    fn from(failure: IosDeviceServiceFailure) -> Self {
        Self::Service(failure)
    }
}

impl From<TrailError> for IosDeviceCallError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl std::fmt::Display for IosDeviceCallError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Service(failure) => failure.fmt(f),
            Self::Trail(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for IosDeviceCallError {}

/// What a missing service means for a device-state tool: the instruments hub exists only with a
/// developer disk image mounted; the others are missing on an iOS that does not have them.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosDeviceMissingService {
    DeveloperDiskImage,
    OsVersion,
}

impl IosDeviceMissingService {
    pub fn reason(self) -> PhysicalDeviceDiagnostic {
        match self {
            Self::DeveloperDiskImage => PhysicalDeviceDiagnostic::DeveloperDiskImageMissing,
            Self::OsVersion => PhysicalDeviceDiagnostic::OsVersionUnsupported,
        }
    }
}

/// How a failure of a device-state tool is told.
pub struct IosDeviceStateToolsErrors;

impl IosDeviceStateToolsErrors {
    /// `kind`: a timeout on a change leaves its outcome unknown.
    pub fn trail_error(
        failure: &IosDeviceServiceFailure,
        capability: ToolCapabilityId,
        operation: &str,
        missing: IosDeviceMissingService,
        device_id: &DeviceId,
        kind: IosDeviceCallKind,
    ) -> TrailError {
        IosDeviceToolsLog::STATE.debug(
            "device state operation failed",
            &[
                ("device", LogValue::id(device_id.as_str())),
                ("capability", LogValue::private(capability.as_str())),
                ("operation", LogValue::private(operation)),
                ("failure", LogValue::private(failure.message())),
            ],
        );
        IosDeviceFailureContainment::trail_error(
            failure,
            kind,
            device_id,
            true,
            IosDeviceFailureContext::Other,
            missing.reason(),
            &[
                trail_base::TrailErrorDetail::new("capability", capability.as_str()),
                trail_base::TrailErrorDetail::new("operation", operation),
            ],
            None,
        )
    }

    /// Any error of a device-state operation: a `TrailError` keeps its meaning, a service failure is
    /// told by [`Self::trail_error`].
    pub fn map(
        error: IosDeviceCallError,
        capability: ToolCapabilityId,
        operation: &str,
        missing: IosDeviceMissingService,
        device_id: &DeviceId,
        kind: IosDeviceCallKind,
    ) -> TrailError {
        match error {
            IosDeviceCallError::Trail(error) => error,
            IosDeviceCallError::Service(failure) => {
                Self::trail_error(&failure, capability, operation, missing, device_id, kind)
            }
        }
    }
}

pub struct IosDeviceToolCall;

impl IosDeviceToolCall {
    /// Runs `body` on the lease holder's platform connection, mapping any failure inside the borrow.
    pub async fn run<C, T, E, F, Fut>(
        access: &DeviceSessionAccess,
        map: impl FnOnce(E) -> TrailError,
        body: F,
    ) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = Result<T, E>>,
    {
        access
            .with_platform_connection::<C, _, _, _>(move |connection| {
                let call = body(connection);
                async move { call.await.map_err(map) }
            })
            .await
    }

    /// The same for a passive access: no lease, a failure never retires the generation, but the
    /// caller still gets the translated `TrailError`.
    pub async fn run_passive<C, T, E, F, Fut>(
        access: &PassiveSessionAccess,
        map: impl FnOnce(E) -> TrailError + Send + 'static,
        body: F,
    ) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        T: Send + 'static,
        E: Send + 'static,
        F: FnOnce(Arc<C>) -> Fut + Send + 'static,
        Fut: Future<Output = Result<T, E>> + Send + 'static,
    {
        access
            .with_platform_connection::<C, _, _, _>(move |connection| {
                let call = body(connection);
                async move { call.await.map_err(map) }
            })
            .await
    }

    /// A device-state tool: the failure is told by [`IosDeviceStateToolsErrors`]. `kind` is what the
    /// call does to the device, which decides what a timeout means.
    pub async fn state<C, T, F, Fut>(
        context: &ToolSessionContext,
        capability: ToolCapabilityId,
        operation: &str,
        missing: IosDeviceMissingService,
        kind: IosDeviceCallKind,
        body: F,
    ) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = Result<T, IosDeviceCallError>>,
    {
        let device_id = context.device_id();
        Self::run(
            &context.access,
            |error| IosDeviceStateToolsErrors::map(error, capability, operation, missing, device_id, kind),
            body,
        )
        .await
    }

    /// A log tool: the failure is told by [`IosDeviceLogsErrors`].
    pub async fn logs<C, T, F, Fut>(context: &ToolSessionContext, operation: &str, body: F) -> TrailResult<T>
    where
        C: ?Sized + Send + Sync + 'static,
        F: FnOnce(Arc<C>) -> Fut,
        Fut: Future<Output = Result<T, IosDeviceCallError>>,
    {
        let device_id = context.device_id();
        Self::run(&context.access, |error| IosDeviceLogsErrors::map(error, operation, device_id), body).await
    }
}
