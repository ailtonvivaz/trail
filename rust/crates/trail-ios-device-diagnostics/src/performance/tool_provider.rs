//! CPU, memory and frame rate of a physical iPhone, over the instruments hub (`sysmontap` and
//! `graphics.opengl`; a developer disk image must be mounted). One call opens both channels, waits
//! for a couple of samples (the first of a tap covers a short window), reads the target process' row
//! and closes them: nothing keeps running on the device afterwards.
//!
//! What the device gives and the model keeps: CPU percent, resident memory, footprint and virtual
//! memory, thread count and cumulative disk bytes of the process. The frame rate and GPU memory are
//! device-wide (not per app), and the frame metrics have no frames-per-second field, so they ride in
//! the diagnostics (`ios_device_graphics_sample`).
//!
//! A sample with neither an app nor a pid samples the Session's selected application (the app under
//! test); with none selected, or one that is not running, it is `unresolved`.

use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;
use trail_diagnostics::{
    PerformanceMetrics, PerformanceNote, PerformanceSample, PerformanceSampleRequest, PerformanceTargetSource,
    PerformanceToolProvider,
};
use trail_ios_device_contracts::{
    IosDeviceCallKind, IosDeviceGraphicsSample, IosDeviceStateToolsConnection, IosDeviceSysmonSample,
};
use trail_logging::LogValue;
use trail_tools::{ToolCapabilityId, ToolSessionContext};

use crate::{
    IosDeviceApplicationProcessResolver, IosDeviceCallError, IosDeviceDiagnosticsProvider, IosDeviceMissingService,
    IosDevicePerformanceMapper, IosDevicePerformanceSampling, IosDeviceToolCall, IosDeviceToolsLog,
};

/// What one performance read found, before it is bound to a Session.
#[derive(Debug, Clone, PartialEq)]
pub struct IosDevicePerformanceReading {
    pub application_id: Option<String>,
    pub process_id: Option<u32>,
    pub source: PerformanceTargetSource,
    pub metrics: PerformanceMetrics,
    pub note: Option<PerformanceNote>,
    pub diagnostics: Vec<SafeDiagnostic>,
}

struct Target {
    process_id: Option<u32>,
    application_id: Option<String>,
    source: PerformanceTargetSource,
    note: Option<PerformanceNote>,
}

#[async_trait]
impl PerformanceToolProvider<ToolSessionContext> for IosDeviceDiagnosticsProvider {
    fn provider_id(&self) -> &str {
        Self::PROVIDER_ID
    }

    async fn sample_performance(
        &self,
        request: &PerformanceSampleRequest,
        context: &ToolSessionContext,
    ) -> TrailResult<PerformanceSample> {
        self.require_ios_device(context)?;
        let device_id = context.device_id();
        let selected = if request.application_id.is_none() && request.process_id.is_none() {
            Self::selected_application_id(context)
        } else {
            None
        };
        let reading = IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Performance,
            "sample",
            IosDeviceMissingService::DeveloperDiskImage,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::read_performance(
                    request,
                    connection.as_ref(),
                    device_id,
                    selected,
                    Self::SAMPLING_INTERVAL_MILLISECONDS,
                    Self::SAMPLING_TIMEOUT,
                )
                .await
            },
        )
        .await?;
        let mut sample = PerformanceSample::new(
            context,
            (self.now)(),
            reading.application_id,
            reading.process_id.map(i64::from),
            reading.source,
            reading.metrics,
        );
        sample.note_code = reading.note;
        sample.diagnostics = reading.diagnostics;
        Ok(sample)
    }
}

/// The steps take the connection, not the Session.
impl IosDeviceDiagnosticsProvider {
    pub const SAMPLING_INTERVAL_MILLISECONDS: u32 = 500;
    pub const SAMPLING_TIMEOUT: Duration = Duration::from_secs(8);

    /// The Session's selected application, read before the platform borrow. A Session without
    /// application context leaves the target unresolved (the sample says so); it does not fail the
    /// sample.
    pub(crate) fn selected_application_id(context: &ToolSessionContext) -> Option<String> {
        match context.access.application_context_snapshot() {
            Ok(snapshot) => snapshot.selected_application_id,
            Err(error) => {
                IosDeviceToolsLog::STATE.debug(
                    "No application context; the performance target stays unresolved",
                    &[("device", LogValue::id(context.device_id().as_str())), ("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }

    pub async fn read_performance(
        request: &PerformanceSampleRequest,
        connection: &dyn IosDeviceStateToolsConnection,
        device_id: &DeviceId,
        selected_application_id: Option<String>,
        interval_milliseconds: u32,
        timeout: Duration,
    ) -> Result<IosDevicePerformanceReading, IosDeviceCallError> {
        let target = Self::resolve_performance_target(request, connection, device_id, selected_application_id).await?;
        let Some(process_id) = target.process_id else {
            return Ok(IosDevicePerformanceReading {
                application_id: target.application_id,
                process_id: None,
                source: PerformanceTargetSource::Unresolved,
                metrics: PerformanceMetrics::default(),
                note: target.note,
                diagnostics: vec![SafeDiagnostic::new(
                    "ios_device_performance_target_unresolved",
                    "No process of the physical iPhone was available for performance sampling.",
                    Vec::new(),
                )],
            });
        };

        let services = connection.performance_services()?;
        let sysmon_services = services.clone();
        // Both channels at once; the frame rate is a bonus, so a failure of it is a diagnostic, not
        // the sample's.
        let (graphics, sysmon) = tokio::join!(
            IosDevicePerformanceSampling::collect(
                2,
                timeout,
                move |events| async move { services.open_graphics(interval_milliseconds, events).await },
                IosDeviceGraphicsSample::decode,
            ),
            IosDevicePerformanceSampling::collect(
                2,
                timeout,
                move |events| async move {
                    sysmon_services.open_sysmon(Some(process_id), interval_milliseconds, events).await
                },
                IosDeviceSysmonSample::decode,
            ),
        );
        let sysmon = sysmon?;

        let mut diagnostics = Vec::new();
        let last = sysmon.last();
        // The device delivers per-process rows only for some processes (a physical iPhone can miss
        // the sysmontap row while the system-wide CPU still arrives). Without the asked pid's row the
        // per-process metrics stay empty and a diagnostic says so; nothing is reported as a zero.
        let metrics = match last.and_then(|sample| sample.process.as_ref()).filter(|row| row.pid == process_id) {
            Some(process) => {
                let metrics = IosDevicePerformanceMapper::metrics(process)?;
                diagnostics.extend(IosDevicePerformanceMapper::missing_metric_diagnostics(process));
                metrics
            }
            None => {
                diagnostics.push(SafeDiagnostic::new(
                    "ios_device_process_metrics_unavailable",
                    "The device does not deliver per-process CPU or memory for this process; system-wide values \
                     are shown.",
                    Vec::new(),
                ));
                PerformanceMetrics::default()
            }
        };
        diagnostics.extend(last.and_then(|sample| IosDevicePerformanceMapper::system_diagnostic(&sample.system)));
        match graphics {
            Ok(samples) => {
                diagnostics.extend(samples.last().map(IosDevicePerformanceMapper::graphics_diagnostic));
            }
            Err(error) => {
                IosDeviceToolsLog::STATE.debug(
                    "the frame-rate channel gave no sample",
                    &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                );
                diagnostics.push(SafeDiagnostic::new(
                    "ios_device_graphics_unavailable",
                    "The device gave no frame-rate sample.",
                    Vec::new(),
                ));
            }
        }
        diagnostics.push(SafeDiagnostic::new(
            "ios_device_performance_frames_device_wide",
            "Frame rate and GPU memory are read for the whole device, not for this process.",
            Vec::new(),
        ));
        Ok(IosDevicePerformanceReading {
            application_id: target.application_id,
            process_id: Some(process_id),
            source: target.source,
            metrics,
            note: None,
            diagnostics,
        })
    }

    async fn resolve_performance_target(
        request: &PerformanceSampleRequest,
        connection: &dyn IosDeviceStateToolsConnection,
        device_id: &DeviceId,
        selected_application_id: Option<String>,
    ) -> Result<Target, IosDeviceCallError> {
        if let Some(process_id) = request.process_id {
            return Ok(Target {
                process_id: Some(u32::try_from(process_id.max(0)).unwrap_or(u32::MAX)),
                application_id: request.application_id.clone(),
                source: PerformanceTargetSource::ExplicitProcess,
                note: None,
            });
        }
        let Some(application_id) = request.application_id.clone().or(selected_application_id) else {
            return Ok(Target {
                process_id: None,
                application_id: None,
                source: PerformanceTargetSource::Unresolved,
                note: Some(PerformanceNote::NoApplicationSelected),
            });
        };
        let services = connection.device_services()?;
        let apps = services.installed_apps(true).await?;
        let processes = services.running_processes().await?;
        let (process_id, installed) = IosDeviceApplicationProcessResolver::resolve(&application_id, &apps, &processes);
        if !installed {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotInstalled,
                "The requested application is not installed on the physical iOS device.",
            )
            .detail("deviceId", device_id.as_str())
            .detail("applicationId", application_id.as_str())
            .into());
        }
        let (source, note) = match process_id {
            Some(_) => (PerformanceTargetSource::Application, None),
            None => (PerformanceTargetSource::Unresolved, Some(PerformanceNote::ApplicationNotRunning)),
        };
        Ok(Target { process_id, application_id: Some(application_id), source, note })
    }
}
