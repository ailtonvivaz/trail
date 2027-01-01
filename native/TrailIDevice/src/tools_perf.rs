//! CPU, memory and frame rate of a physical iPhone over the generation's tunnel (T2-d, ABI 9): the instruments
//! `sysmontap` (system and per-process counters) and `graphics.opengl` (Core Animation FPS and GPU memory), both on
//! the DVT service hub (`com.apple.instruments.dtservicehub`, which exists only with a developer disk image mounted:
//! a device without one answers `unsupported`).
//!
//! Each source is a channel (`TrailIDeviceChannel`) with its own DVT connection and task. Events are
//! `{"kind":"element","value":<sample>}` then the terminal `{"kind":"ended",...}`:
//! - sysmon sample: `{"kind":"sysmon","timestampMicros":n,"system":{"cpuTotalLoad":n|null,"enabledCpus":n|null},
//!   "process":{"pid","name","cpuUsage","physFootprintBytes","residentBytes","virtualBytes","threadCount",
//!   "diskReadBytes","diskWrittenBytes"}|null}` (`process` is null when no pid was asked for or the pid is not in
//!   the sample; every counter the device did not report is null);
//! - graphics sample: `{"kind":"graphics","timestampMicros":n,"fps":n,"gpuAllocatedBytes":n,"gpuInUseBytes":n,
//!   "gpuDriverInUseBytes":n,"gpuBundle":s,"recoveryCount":n}`.
//! `timestampMicros` is this Mac's clock when the sample was read.

use std::ffi::{c_char, c_void};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use idevice::ReadWrite;
use idevice::dvt::device_info::DeviceInfoClient;
use idevice::dvt::graphics::{GraphicsClient, GraphicsSample};
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::dvt::sysmontap::{SysmontapClient, SysmontapConfig, SysmontapSample};
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use serde_json::{Value as Json, json};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

use crate::generation::{EventSink, Failure, TrailIDeviceGeneration};
use crate::tools::{ChannelShared, ChannelSink, ToolsCommand, TrailIDeviceChannel, TrailIDeviceChannelCallback, failure};
use crate::tools_channel::{CALL_TIMEOUT, connect_service, fail_open, open_event_channel};

type Dvt = RemoteServerClient<Box<dyn ReadWrite>>;

/// Shortest and longest sampling interval the daemon may ask for.
const MIN_INTERVAL_MS: u32 = 100;
const MAX_INTERVAL_MS: u32 = 10_000;
/// The per-process attributes Trail wants, in the order of its row mapping; the device's own list decides which
/// exist.
const WANTED_PROCESS_ATTRIBUTES: [&str; 9] = [
    "pid",
    "name",
    "cpuUsage",
    "physFootprint",
    "memResidentSize",
    "memVirtualSize",
    "threadCount",
    "diskBytesRead",
    "diskBytesWritten",
];

fn now_micros() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |elapsed| elapsed.as_micros() as i64)
}

fn clamp_interval(interval_ms: u32) -> u32 {
    interval_ms.clamp(MIN_INTERVAL_MS, MAX_INTERVAL_MS)
}

// ---------------------------------------------------------------------------------------------
// Mapping (pure, tested)

/// A plist number as JSON (integer when whole), `null` for anything else.
fn number(value: &plist::Value) -> Json {
    match value {
        plist::Value::Integer(integer) => integer
            .as_signed()
            .map(Json::from)
            .or_else(|| integer.as_unsigned().map(Json::from))
            .unwrap_or(Json::Null),
        plist::Value::Real(real) => serde_json::Number::from_f64(*real).map_or(Json::Null, Json::Number),
        _ => Json::Null,
    }
}

/// The attributes to ask for: the wanted ones the device lists, in the wanted order, `pid` always first (the
/// mapping keys on it).
pub(crate) fn choose_process_attributes(available: &[String]) -> Vec<String> {
    WANTED_PROCESS_ATTRIBUTES
        .iter()
        .filter(|wanted| available.iter().any(|name| name == *wanted))
        .map(|name| (*name).to_string())
        .collect()
}

/// One process row (values in the order of `attributes`) as the sample's `process` object.
pub(crate) fn process_json(attributes: &[String], row: &[plist::Value], pid: u32) -> Json {
    let value = |name: &str| {
        attributes
            .iter()
            .position(|attribute| attribute == name)
            .and_then(|index| row.get(index))
            .cloned()
    };
    let numeric = |name: &str| value(name).as_ref().map_or(Json::Null, number);
    json!({
        "pid": pid,
        "name": value("name").and_then(|value| value.into_string()),
        "cpuUsage": numeric("cpuUsage"),
        "physFootprintBytes": numeric("physFootprint"),
        "residentBytes": numeric("memResidentSize"),
        "virtualBytes": numeric("memVirtualSize"),
        "threadCount": numeric("threadCount"),
        "diskReadBytes": numeric("diskBytesRead"),
        "diskWrittenBytes": numeric("diskBytesWritten"),
    })
}

/// The channel value of one sysmontap sample; `pid` selects the process row to report.
pub(crate) fn sysmon_json(sample: &SysmontapSample, attributes: &[String], pid: Option<u32>, at_micros: i64) -> Json {
    let system = sample.system_cpu_usage.as_ref();
    let process = pid.and_then(|pid| {
        let row = sample.processes.as_ref()?.get(&pid.to_string())?.as_array()?;
        Some(process_json(attributes, row, pid))
    });
    json!({
        "kind": "sysmon",
        "timestampMicros": at_micros,
        "system": {
            "cpuTotalLoad": system.and_then(|usage| usage.get("CPU_TotalLoad")).map_or(Json::Null, number),
            "enabledCpus": system.and_then(|usage| usage.get("EnabledCPUs")).map_or(Json::Null, number),
        },
        "process": process,
    })
}

/// The channel value of one graphics sample.
pub(crate) fn graphics_json(sample: &GraphicsSample, at_micros: i64) -> Json {
    json!({
        "kind": "graphics",
        "timestampMicros": at_micros,
        "fps": serde_json::Number::from_f64(sample.fps).map_or(Json::Null, Json::Number),
        "gpuAllocatedBytes": sample.alloc_system_memory,
        "gpuInUseBytes": sample.in_use_system_memory,
        "gpuDriverInUseBytes": sample.in_use_system_memory_driver,
        "gpuBundle": sample.gpu_bundle_name,
        "recoveryCount": sample.recovery_count,
    })
}

// ---------------------------------------------------------------------------------------------
// Actor side

/// Ends a channel task's open phase: the task answers once, after its setup, so the open reports the real error.
pub(crate) async fn await_ready(
    ready: oneshot::Receiver<Result<(), Failure>>,
    task: JoinHandle<()>,
    what: &str,
) -> Result<JoinHandle<()>, Failure> {
    let task = crate::tools_channel::AbortOnDrop::new(task);
    match tokio::time::timeout(CALL_TIMEOUT * 3, ready).await {
        Ok(Ok(Ok(()))) => Ok(task.disarm()),
        Ok(Ok(Err(failure))) => Err(failure),
        Ok(Err(_)) => Err(("unavailable", format!("the {what} task ended while opening"))),
        Err(_) => Err(("timeout", format!("opening the {what} timed out"))),
    }
}

/// Opens the sysmontap channel: connects the DVT hub, asks the device which attributes it has, configures and
/// starts the tap, then streams samples. `pid` selects the process to report (`None`: system only).
pub(crate) async fn open_sysmon(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    pid: Option<u32>,
    interval_ms: u32,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) -> Result<JoinHandle<()>, Failure> {
    let dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let (ready_tx, ready_rx) = oneshot::channel();
    let events = *events;
    let task = tokio::spawn(run_sysmon(dvt, pid, clamp_interval(interval_ms), sink, shared, ready_tx, events));
    await_ready(ready_rx, task, "sysmontap").await
}

async fn start_sysmon<'a>(
    dvt: &'a mut Dvt,
    interval_ms: u32,
) -> Result<(SysmontapClient<'a, Box<dyn ReadWrite>>, Vec<String>), Failure> {
    // The attribute lists come from the device; the info channel is released before the tap's channel opens.
    let (available, system_attributes) = {
        let mut info = DeviceInfoClient::new(dvt).await.map_err(|error| failure(&error))?;
        let process = info.sysmon_process_attributes().await.map_err(|error| failure(&error))?;
        let system = info.sysmon_system_attributes().await.map_err(|error| failure(&error))?;
        (process, system)
    };
    let attributes = choose_process_attributes(&available);
    if attributes.is_empty() {
        return Err(("other", "the device lists none of the process attributes Trail reads".to_string()));
    }
    let mut tap = SysmontapClient::new(dvt).await.map_err(|error| failure(&error))?;
    // The system attributes are required: with an empty list iOS 27 closes the connection on the first sample
    // (iPhone 15 Pro). They are the device's own list, as pymobiledevice3 asks.
    let config = SysmontapConfig { interval_ms, process_attributes: attributes.clone(), system_attributes };
    tap.set_config(&config).await.map_err(|error| failure(&error))?;
    tap.start().await.map_err(|error| failure(&error))?;
    Ok((tap, attributes))
}

async fn run_sysmon(
    mut dvt: Dvt,
    pid: Option<u32>,
    interval_ms: u32,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
    ready: oneshot::Sender<Result<(), Failure>>,
    events: EventSink,
) {
    let (mut tap, attributes) = match tokio::time::timeout(CALL_TIMEOUT * 2, start_sysmon(&mut dvt, interval_ms)).await {
        Ok(Ok(started)) => started,
        Ok(Err(failure)) => {
            events.issue(format!("starting sysmontap failed: {}", failure.1));
            let _ = ready.send(Err(failure));
            return;
        }
        Err(_) => {
            let _ = ready.send(Err(("timeout", "starting sysmontap timed out".to_string())));
            return;
        }
    };
    let _ = ready.send(Ok(()));
    let error = loop {
        match tap.next_sample().await {
            Ok(sample) => {
                let value = sysmon_json(&sample, &attributes, pid, now_micros());
                if !sink.deliver(&shared, &json!({"kind": "element", "value": value})) {
                    return;
                }
            }
            Err(error) => break failure(&error),
        }
    };
    sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": error.0, "message": error.1}}));
}

/// Opens the graphics channel (frame rate and GPU memory).
pub(crate) async fn open_graphics(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    interval_ms: u32,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
) -> Result<JoinHandle<()>, Failure> {
    let dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let (ready_tx, ready_rx) = oneshot::channel();
    let events = *events;
    let task = tokio::spawn(run_graphics(dvt, clamp_interval(interval_ms), sink, shared, ready_tx, events));
    await_ready(ready_rx, task, "graphics").await
}

async fn run_graphics(
    mut dvt: Dvt,
    interval_ms: u32,
    sink: ChannelSink,
    shared: Arc<ChannelShared>,
    ready: oneshot::Sender<Result<(), Failure>>,
    events: EventSink,
) {
    let mut client = match GraphicsClient::new(&mut dvt).await {
        Ok(client) => client,
        Err(error) => {
            events.issue(format!("opening the graphics channel failed: {error}"));
            let _ = ready.send(Err(failure(&error)));
            return;
        }
    };
    let interval = Duration::from_millis(u64::from(interval_ms)).as_secs_f64();
    match tokio::time::timeout(CALL_TIMEOUT, client.start_sampling(interval)).await {
        Ok(Ok(())) => {}
        Ok(Err(error)) => {
            events.issue(format!("starting graphics sampling failed: {error}"));
            let _ = ready.send(Err(failure(&error)));
            return;
        }
        Err(_) => {
            let _ = ready.send(Err(("timeout", "starting graphics sampling timed out".to_string())));
            return;
        }
    }
    let _ = ready.send(Ok(()));
    let error = loop {
        match client.sample().await {
            Ok(sample) => {
                let value = graphics_json(&sample, now_micros());
                if !sink.deliver(&shared, &json!({"kind": "element", "value": value})) {
                    return;
                }
            }
            Err(error) => break failure(&error),
        }
    };
    sink.deliver(&shared, &json!({"kind": "ended", "error": {"kind": error.0, "message": error.1}}));
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opens the CPU/memory channel (`sysmontap`). `pid` -1 reports the system only; otherwise the sample also carries
/// that process' row. `interval_ms` is clamped to 100...10000. Events as in the module doc, delivered to `callback`
/// on the generation thread. Callback, `context` and close rules as for
/// `trail_idevice_generation_coredevice_stream_open`; end it with `trail_idevice_channel_close`. `*out_json` is
/// `{"ok":true,"error":null}` or an error (`kind` `rejected|unavailable|timeout|unsupported|other`; `unsupported` =
/// no developer disk image mounted). Returns NULL on failure. Blocks (bounded to ~55 s).
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer; `context` valid until `trail_idevice_channel_close`
/// returns, or until this call returns NULL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_sysmontap_open(
    generation: *const TrailIDeviceGeneration,
    pid: i64,
    interval_ms: u32,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let pid = match pid {
        -1 => None,
        1..=0xFFFF_FFFF => Some(pid as u32),
        _ => return fail_open(out_json, ("rejected", "the pid must be -1 (system only) or a process id".to_string())),
    };
    unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenSysmon { pid, interval_ms, sink, shared, reply }
        })
    }
}

/// Opens the frame-rate channel (`graphics.opengl`): Core Animation FPS and GPU memory for the whole device.
/// `interval_ms` is clamped to 100...10000. Same rules as `trail_idevice_generation_sysmontap_open`.
///
/// # Safety
/// As `trail_idevice_generation_sysmontap_open`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_graphics_open(
    generation: *const TrailIDeviceGeneration,
    interval_ms: u32,
    callback: TrailIDeviceChannelCallback,
    context: *mut c_void,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceChannel {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    unsafe {
        open_event_channel(generation, callback, context, out_json, |sink, shared, reply| {
            ToolsCommand::OpenGraphics { interval_ms, sink, shared, reply }
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn int(value: i64) -> plist::Value {
        plist::Value::Integer(value.into())
    }

    fn names(list: &[&str]) -> Vec<String> {
        list.iter().map(|name| (*name).to_string()).collect()
    }

    #[test]
    fn only_the_attributes_the_device_has_are_asked_for_in_our_order() {
        let available = names(&["name", "cpuUsage", "threadCount", "somethingElse", "pid", "physFootprint"]);
        assert_eq!(
            choose_process_attributes(&available),
            names(&["pid", "name", "cpuUsage", "physFootprint", "threadCount"])
        );
        assert!(choose_process_attributes(&names(&["x"])).is_empty());
    }

    #[test]
    fn a_process_row_maps_by_attribute_position_and_leaves_gaps_null() {
        let attributes = names(&["pid", "name", "cpuUsage", "physFootprint"]);
        let row = vec![int(412), plist::Value::String("Example".into()), plist::Value::Real(12.5), int(52_428_800)];
        let json = process_json(&attributes, &row, 412);
        assert_eq!(json["pid"], 412);
        assert_eq!(json["name"], "Example");
        assert_eq!(json["cpuUsage"], 12.5);
        assert_eq!(json["physFootprintBytes"], 52_428_800);
        assert_eq!(json["threadCount"], Json::Null);
        assert_eq!(json["residentBytes"], Json::Null);
    }

    #[test]
    fn a_sample_reports_the_system_cpu_and_the_asked_process_only() {
        let attributes = names(&["pid", "cpuUsage"]);
        let mut processes = plist::Dictionary::new();
        processes.insert("412".into(), plist::Value::Array(vec![int(412), plist::Value::Real(3.0)]));
        processes.insert("1".into(), plist::Value::Array(vec![int(1), plist::Value::Real(0.1)]));
        let mut usage = plist::Dictionary::new();
        usage.insert("CPU_TotalLoad".into(), plist::Value::Real(41.5));
        usage.insert("EnabledCPUs".into(), int(6));
        let sample = SysmontapSample { processes: Some(processes), system: None, system_cpu_usage: Some(usage) };

        let with_pid = sysmon_json(&sample, &attributes, Some(412), 7);
        assert_eq!(with_pid["kind"], "sysmon");
        assert_eq!(with_pid["timestampMicros"], 7);
        assert_eq!(with_pid["system"]["cpuTotalLoad"], 41.5);
        assert_eq!(with_pid["system"]["enabledCpus"], 6);
        assert_eq!(with_pid["process"]["cpuUsage"], 3.0);

        assert_eq!(sysmon_json(&sample, &attributes, Some(999), 7)["process"], Json::Null);
        assert_eq!(sysmon_json(&sample, &attributes, None, 7)["process"], Json::Null);
    }

    #[test]
    fn a_sample_without_cpu_usage_has_null_system_fields() {
        let sample = SysmontapSample { processes: None, system: None, system_cpu_usage: None };
        let json = sysmon_json(&sample, &[], None, 1);
        assert_eq!(json["system"]["cpuTotalLoad"], Json::Null);
    }

    #[test]
    fn a_graphics_sample_becomes_json() {
        let sample = GraphicsSample {
            timestamp: 5,
            fps: 59.5,
            alloc_system_memory: 100,
            in_use_system_memory: 60,
            in_use_system_memory_driver: 10,
            gpu_bundle_name: "Built-In".into(),
            recovery_count: 0,
        };
        let json = graphics_json(&sample, 9);
        assert_eq!(json["kind"], "graphics");
        assert_eq!(json["fps"], 59.5);
        assert_eq!(json["gpuInUseBytes"], 60);
        assert_eq!(json["gpuBundle"], "Built-In");
    }

    #[test]
    fn the_interval_is_clamped() {
        assert_eq!(clamp_interval(1), MIN_INTERVAL_MS);
        assert_eq!(clamp_interval(500), 500);
        assert_eq!(clamp_interval(u32::MAX), MAX_INTERVAL_MS);
    }
}
