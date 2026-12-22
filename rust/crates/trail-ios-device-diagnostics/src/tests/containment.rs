//! A service failure becomes a `TrailError` inside the Session's borrow, so only a lost tunnel
//! retires the Session.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceDisconnection;
use trail_diagnostics::{
    CrashEvidenceProvider, CrashWatchTarget, LogArchiveExportRequest, LogArchiveExportToolProvider,
    PerformanceSampleRequest, PerformanceToolProvider,
};
use trail_ios_device_contracts::IosDeviceServiceFailure;
use trail_runtime::{SessionComponentFailure, SessionLifecycleState};
use trail_session::SessionGenerationEvent;
use trail_tools::ToolSessionContext;

use super::support::*;
use crate::IosDeviceDiagnosticsProvider;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Call {
    Performance,
    LogsExport,
    CrashHistory,
}

const CALLS: [Call; 3] = [Call::Performance, Call::LogsExport, Call::CrashHistory];

/// Runs `call` against a device failing with `failure`; returns the error and whether the Session is
/// still ready.
async fn run(call: Call, failure: IosDeviceServiceFailure) -> (TrailError, bool) {
    let device = FakeDevice::new(Script { failure: Some(failure.clone()), ..Script::default() });
    let services_failure = (call == Call::CrashHistory).then_some(failure);
    let runtime = runtime(FakeConnection { device, services_failure });
    let mut generations = runtime.session_generations(&device_id());
    let handle = open_session(&runtime).await;
    let Some(SessionGenerationEvent::Ready(passive)) = generations.next().await else {
        panic!("the Session generation was not announced");
    };

    let provider = IosDeviceDiagnosticsProvider::new("/private/tmp/trail-ios-device-diagnostics-tests");
    let context = ToolSessionContext::new(handle.access());
    let result: TrailResult<()> = match call {
        Call::Performance => {
            let request = PerformanceSampleRequest::new(None, Some(1_234)).unwrap();
            provider.sample_performance(&request, &context).await.map(drop)
        }
        Call::LogsExport => {
            // The backfill reads the in-memory ring; the export is the logs call that reaches the
            // device.
            let directory = tempfile::tempdir().unwrap();
            let request = LogArchiveExportRequest::new(None, directory.path().to_str().unwrap()).unwrap();
            provider.export_log_archive(&request, &context).await.map(drop)
        }
        Call::CrashHistory => {
            let target = CrashWatchTarget { device_id: device_id(), applications: Vec::new(), session: Some(passive) };
            provider.history(&target).await.map(drop)
        }
    };
    let ready = runtime
        .session_snapshots()
        .iter()
        .any(|session| session.device_id == device_id() && session.state == SessionLifecycleState::Ready);
    if ready {
        // The same generation still serves its owner.
        handle.access().ping().await.unwrap();
    }
    handle.close();
    runtime.shutdown().await;
    (result.unwrap_err(), ready)
}

#[tokio::test]
async fn a_timeout_keeps_the_session() {
    for call in CALLS {
        let (error, ready) = run(call, IosDeviceServiceFailure::Timeout("no answer".into())).await;
        assert_eq!(error.code, TrailErrorCode::Timeout, "{call:?}");
        assert!(error.spares_session(), "{call:?}");
        assert!(error.is_generation_intact(), "{call:?}");
        assert!(ready, "{call:?}");
    }
}

#[tokio::test]
async fn a_lost_tunnel_is_a_disconnection_and_retires_the_session() {
    for call in CALLS {
        let (error, ready) = run(call, IosDeviceServiceFailure::TunnelLost("link down".into())).await;
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady, "{call:?}");
        assert!(error.is_device_disconnection(), "{call:?}");
        assert!(!error.spares_session(), "{call:?}");
        // A passive access (crash evidence) never retires a generation, whatever the failure.
        assert_eq!(ready, call == Call::CrashHistory, "{call:?}");
    }
}
