//! The running processes with the device's own "in front" flag (`foregroundRunning`), over the instruments
//! `deviceinfo` channel (DVT service hub; it exists only with a developer disk image mounted, a device without one
//! answers `unsupported`). The daemon decides which process is the foreground application (system UI services also
//! report `foregroundRunning`); this file is mechanism.
//!
//! Answer: `{"ok":true,"processes":[{"pid":n,"name":s,"realAppName":s,"isApplication":bool,
//! "foregroundRunning":bool|null}],"error":null}`; `foregroundRunning` is null when the device omits it.

use std::ffi::c_char;

use idevice::ReadWrite;
use idevice::dvt::device_info::{DeviceInfoClient, RunningProcess};
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use serde_json::{Value as Json, json};

use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{ToolOp, ToolOutput, failure, run_json};
use crate::tools_channel::{CALL_TIMEOUT, connect_service};

type Dvt = RemoteServerClient<Box<dyn ReadWrite>>;

/// The JSON of the process list (testable without a device).
pub(crate) fn processes_json(processes: &[RunningProcess]) -> Json {
    let rows: Vec<Json> = processes
        .iter()
        .map(|process| {
            json!({
                "pid": process.pid,
                "name": process.name,
                "realAppName": process.real_app_name,
                "isApplication": process.is_application,
                "foregroundRunning": process.foreground_running,
            })
        })
        .collect();
    json!({"processes": rows})
}

/// Connects the instruments hub and reads `runningProcesses` once.
pub(crate) async fn read(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
) -> Result<ToolOutput, Failure> {
    let mut dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let read = async {
        let mut info = DeviceInfoClient::new(&mut dvt).await?;
        info.running_processes().await
    };
    match tokio::time::timeout(CALL_TIMEOUT, read).await {
        Ok(Ok(processes)) => Ok(ToolOutput::fields(processes_json(&processes))),
        Ok(Err(error)) => {
            events.issue(format!("reading the foreground processes failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "reading the foreground processes timed out".to_string())),
    }
}

/// Running processes with the foreground flag (`foregroundRunning`) from the instruments `deviceinfo` channel:
/// `{"ok":true,"processes":[{"pid":n,"name":s,"realAppName":s,"isApplication":bool,"foregroundRunning":bool|null}],
/// "error":null}` or an error like `trail_idevice_generation_apps_json` (`unsupported` = no developer disk image
/// mounted). Blocks (bounded to ~25 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` must be null or a live handle from `trail_idevice_generation_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_foreground_processes_json(
    generation: *const TrailIDeviceGeneration,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::ForegroundProcesses)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(pid: u32, name: &str, foreground: Option<bool>) -> RunningProcess {
        RunningProcess {
            pid,
            name: name.to_string(),
            real_app_name: format!("/private/var/containers/Bundle/Application/X/{name}.app"),
            is_application: true,
            start_page_count: 0,
            foreground_running: foreground,
        }
    }

    #[test]
    fn maps_each_field_and_keeps_a_missing_flag_null() {
        let value = processes_json(&[process(1025, "Sample", Some(true)), process(7, "InputUI", None)]);
        let rows = value["processes"].as_array().unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0]["pid"], 1025);
        assert_eq!(rows[0]["name"], "Sample");
        assert_eq!(rows[0]["isApplication"], true);
        assert_eq!(rows[0]["foregroundRunning"], true);
        assert!(rows[1]["foregroundRunning"].is_null());
        assert!(rows[0]["realAppName"].as_str().unwrap().ends_with("Sample.app"));
    }
}
