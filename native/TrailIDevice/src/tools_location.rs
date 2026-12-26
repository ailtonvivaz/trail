//! Location simulation on a physical iPhone over the generation's tunnel (T2-a, ABI 9): the instruments
//! `LocationSimulation` channel of the DVT hub (`com.apple.instruments.dtservicehub`, developer disk image
//! required: a device without one answers `unsupported`).
//!
//! The simulation lives only while the DVT connection that set it stays open, so its state is a handle
//! (`TrailIDeviceLocationSimulation`): `open` connects and sets the first position, `set` moves it, `close` clears
//! the simulation on the device and drops the connection. Whether the device also clears it by itself when the
//! connection drops is not established, so the daemon never relies on it: it records the simulation in the
//! restore ledger before opening and clears it at the end of the Session or, after a daemon crash, at the
//! next acquisition through `trail_idevice_generation_location_clear_json` (a standalone clear, no handle).
//!
//! The DVT connection is owned by a task on the generation's runtime that serves the handle's commands one at a
//! time. A handle freed without `close` (a bug) makes the task clear the simulation, best effort, before it ends;
//! a generation that closes first aborts the task, which is why the ledger exists.
//! Coordinates are validated here (finite, latitude -90...90, longitude -180...180); policy (confirmation, what to
//! restore) lives in the daemon.

use std::ffi::c_char;

use idevice::ReadWrite;
use idevice::dvt::location_simulation::LocationSimulationClient;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::rsd::RsdHandshake;
use idevice::tcp::handle::AdapterHandle;
use serde_json::json;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;

use crate::generation::{EventSink, Failure, Request, TrailIDeviceGeneration, submit};
use crate::tools::{ToolOp, ToolOutput, ToolsCommand, error_json, failure, ok_json, run_json, write_json};
use crate::tools_channel::{CALL_TIMEOUT, connect_service};

type Dvt = RemoteServerClient<Box<dyn ReadWrite>>;

/// What the handle asks of the task that owns the simulation.
pub(crate) enum LocationCommand {
    Set { latitude: f64, longitude: f64, reply: oneshot::Sender<Result<(), Failure>> },
    /// Clears the simulation on the device; the task ends after it.
    Clear { reply: oneshot::Sender<Result<(), Failure>> },
}

/// Validates a coordinate pair.
pub(crate) fn validate(latitude: f64, longitude: f64) -> Result<(), String> {
    if !latitude.is_finite() || !longitude.is_finite() {
        return Err("the coordinates must be finite numbers".to_string());
    }
    if !(-90.0..=90.0).contains(&latitude) {
        return Err("the latitude must be -90...90".to_string());
    }
    if !(-180.0..=180.0).contains(&longitude) {
        return Err("the longitude must be -180...180".to_string());
    }
    Ok(())
}

async fn set_position(
    client: &mut LocationSimulationClient<'_, Box<dyn ReadWrite>>,
    latitude: f64,
    longitude: f64,
    events: EventSink,
) -> Result<(), Failure> {
    match tokio::time::timeout(CALL_TIMEOUT, client.set(latitude, longitude)).await {
        Ok(Ok(())) => Ok(()),
        Ok(Err(error)) => {
            events.issue(format!("setting the simulated location failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "setting the simulated location timed out".to_string())),
    }
}

async fn clear_position(
    client: &mut LocationSimulationClient<'_, Box<dyn ReadWrite>>,
    events: EventSink,
) -> Result<(), Failure> {
    match tokio::time::timeout(CALL_TIMEOUT, client.clear()).await {
        Ok(Ok(())) => Ok(()),
        Ok(Err(error)) => {
            events.issue(format!("clearing the simulated location failed: {error}"));
            Err(failure(&error))
        }
        Err(_) => Err(("timeout", "clearing the simulated location timed out".to_string())),
    }
}

/// Connects the DVT hub, sets the first position and spawns the task that owns the simulation.
pub(crate) async fn open(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
    latitude: f64,
    longitude: f64,
) -> Result<(JoinHandle<()>, mpsc::UnboundedSender<LocationCommand>), Failure> {
    let dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let (commands_tx, commands_rx) = mpsc::unbounded_channel();
    let (ready_tx, ready_rx) = oneshot::channel();
    let events = *events;
    let task = crate::tools_channel::AbortOnDrop::new(tokio::spawn(run(
        dvt,
        latitude,
        longitude,
        commands_rx,
        ready_tx,
        events,
    )));
    match tokio::time::timeout(CALL_TIMEOUT * 3, ready_rx).await {
        Ok(Ok(Ok(()))) => Ok((task.disarm(), commands_tx)),
        Ok(Ok(Err(failure))) => Err(failure),
        Ok(Err(_)) => Err(("unavailable", "the location task ended while opening".to_string())),
        Err(_) => Err(("timeout", "opening the location simulation timed out".to_string())),
    }
}

async fn run(
    mut dvt: Dvt,
    latitude: f64,
    longitude: f64,
    mut commands: mpsc::UnboundedReceiver<LocationCommand>,
    ready: oneshot::Sender<Result<(), Failure>>,
    events: EventSink,
) {
    let mut client = match LocationSimulationClient::new(&mut dvt).await {
        Ok(client) => client,
        Err(error) => {
            events.issue(format!("opening the location channel failed: {error}"));
            let _ = ready.send(Err(failure(&error)));
            return;
        }
    };
    let first = set_position(&mut client, latitude, longitude, events).await;
    let opened = first.is_ok();
    let _ = ready.send(first);
    if !opened {
        return;
    }
    loop {
        match commands.recv().await {
            Some(LocationCommand::Set { latitude, longitude, reply }) => {
                let _ = reply.send(set_position(&mut client, latitude, longitude, events).await);
            }
            Some(LocationCommand::Clear { reply }) => {
                let _ = reply.send(clear_position(&mut client, events).await);
                return;
            }
            None => {
                // The handle was freed without `close`: clear, best effort (a failure is already in the debug log).
                let _ = clear_position(&mut client, events).await;
                return;
            }
        }
    }
}

/// A standalone clear: connects the hub, clears, drops. For the restore ledger when no handle is alive.
pub(crate) async fn clear_once(
    adapter: &mut AdapterHandle,
    rsd: &mut RsdHandshake,
    events: &EventSink,
) -> Result<ToolOutput, Failure> {
    let mut dvt: Dvt = connect_service(adapter, rsd, "the instruments service").await?;
    let mut client = LocationSimulationClient::new(&mut dvt).await.map_err(|error| {
        events.issue(format!("opening the location channel failed: {error}"));
        failure(&error)
    })?;
    clear_position(&mut client, *events).await?;
    Ok(ToolOutput::fields(json!({})))
}

// ---------------------------------------------------------------------------------------------
// C ABI

/// Opaque handle the daemon holds for one location simulation of a generation.
pub struct TrailIDeviceLocationSimulation {
    id: u64,
    commands: mpsc::UnboundedSender<LocationCommand>,
    requests: mpsc::WeakUnboundedSender<Request>,
}

/// Starts a location simulation at `latitude`/`longitude` and answers its handle. `*out_json` is
/// `{"ok":true,"error":null}` or `{"ok":false,"error":{"kind":"rejected|unavailable|refused|timeout|unsupported|
/// other","message":"..."}}` (`unsupported` = no developer disk image mounted; `rejected` = invalid coordinates).
/// Returns NULL on failure. Blocks (bounded to ~55 s). End it with `trail_idevice_location_simulation_close`.
///
/// # Safety
/// `generation` null or live; `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_location_simulation_open(
    generation: *const TrailIDeviceGeneration,
    latitude: f64,
    longitude: f64,
    out_json: *mut *mut c_char,
) -> *mut TrailIDeviceLocationSimulation {
    if out_json.is_null() {
        return std::ptr::null_mut();
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let fail = |failure: Failure| {
        write_json(out_json, error_json(&failure));
        std::ptr::null_mut()
    };
    if let Err(message) = validate(latitude, longitude) {
        return fail(("rejected", message));
    }
    let Some(requests) = generation.weak_requests() else {
        return fail(("unavailable", "the generation is closed".to_string()));
    };
    let (reply, answer) = oneshot::channel();
    if let Err(failure) = submit(generation, Request::Tools(ToolsCommand::OpenLocation { latitude, longitude, reply })) {
        return fail(failure);
    }
    match answer.blocking_recv() {
        Ok(Ok((id, commands))) => {
            write_json(out_json, ok_json(json!({})));
            Box::into_raw(Box::new(TrailIDeviceLocationSimulation { id, commands, requests }))
        }
        Ok(Err(failure)) => fail(failure),
        Err(_) => fail(("unavailable", "the generation thread ended".to_string())),
    }
}

/// Sends `command` to the simulation's task and waits for its answer.
fn command(
    simulation: &TrailIDeviceLocationSimulation,
    make: impl FnOnce(oneshot::Sender<Result<(), Failure>>) -> LocationCommand,
) -> Result<(), Failure> {
    let (reply, answer) = oneshot::channel();
    simulation
        .commands
        .send(make(reply))
        .map_err(|_| ("unavailable", "the location simulation ended".to_string()))?;
    // The task answers within its own deadline (a dead task drops the reply).
    answer.blocking_recv().map_err(|_| ("unavailable", "the location simulation ended".to_string()))?
}

/// Moves the simulation to `latitude`/`longitude`. `*out_json` is `{"ok":true,"error":null}` or an error as for
/// `trail_idevice_generation_location_simulation_open`. Blocks (bounded to ~15 s). All outputs stay NULL for a NULL
/// handle.
///
/// # Safety
/// `simulation` null or a handle from `trail_idevice_generation_location_simulation_open` not closed yet;
/// `out_json` a valid pointer.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_location_simulation_set(
    simulation: *const TrailIDeviceLocationSimulation,
    latitude: f64,
    longitude: f64,
    out_json: *mut *mut c_char,
) {
    if out_json.is_null() {
        return;
    }
    unsafe { *out_json = std::ptr::null_mut() };
    let Some(simulation) = (unsafe { simulation.as_ref() }) else {
        return;
    };
    if let Err(message) = validate(latitude, longitude) {
        write_json(out_json, error_json(&("rejected", message)));
        return;
    }
    let outcome = command(simulation, |reply| LocationCommand::Set { latitude, longitude, reply });
    write_json(out_json, outcome.map_or_else(|failure| error_json(&failure), |()| ok_json(json!({}))));
}

/// Clears the simulation on the device, ends its task and frees the handle (do not use or close it again, whatever
/// the answer). `*out_json` is `{"ok":true,"error":null}` when the device confirmed the clear, otherwise an error
/// (the simulation may then still be set: the daemon keeps its ledger entry and retries with
/// `trail_idevice_generation_location_clear_json`). Blocks (bounded to ~15 s). NULL is a no-op.
///
/// # Safety
/// `simulation` null or a handle not closed yet; `out_json` null or valid.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_location_simulation_close(
    simulation: *mut TrailIDeviceLocationSimulation,
    out_json: *mut *mut c_char,
) {
    if !out_json.is_null() {
        unsafe { *out_json = std::ptr::null_mut() };
    }
    if simulation.is_null() {
        return;
    }
    let simulation = unsafe { Box::from_raw(simulation) };
    let cleared = command(&simulation, |reply| LocationCommand::Clear { reply });
    // The task ended after the clear; this only drops its entry from the actor (a no-op when the actor is gone).
    if let Some(requests) = simulation.requests.upgrade() {
        let (reply, answer) = oneshot::channel();
        if requests.send(Request::Tools(ToolsCommand::CloseChannel { id: simulation.id, reply })).is_ok() {
            let _ = answer.blocking_recv();
        }
    }
    write_json(out_json, cleared.map_or_else(|failure| error_json(&failure), |()| ok_json(json!({}))));
}

/// Clears a location simulation on the device without a handle: connects the hub, clears, disconnects. For the
/// restore ledger after a crash or a lost connection. `{"ok":true,"error":null}` or an error as for
/// `trail_idevice_generation_location_simulation_open`. Blocks (bounded to ~25 s). NULL only for a NULL handle.
///
/// # Safety
/// `generation` must be null or a live handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn trail_idevice_generation_location_clear_json(
    generation: *const TrailIDeviceGeneration,
) -> *mut c_char {
    let Some(generation) = (unsafe { generation.as_ref() }) else {
        return std::ptr::null_mut();
    };
    run_json(generation, ToolOp::LocationClear)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coordinates_are_range_checked() {
        assert!(validate(-23.55, -46.63).is_ok());
        assert!(validate(90.0, 180.0).is_ok());
        assert!(validate(-90.0, -180.0).is_ok());
        assert!(validate(90.1, 0.0).unwrap_err().contains("latitude"));
        assert!(validate(0.0, -180.5).unwrap_err().contains("longitude"));
        assert!(validate(f64::NAN, 0.0).unwrap_err().contains("finite"));
        assert!(validate(0.0, f64::INFINITY).unwrap_err().contains("finite"));
    }

    #[tokio::test]
    async fn a_command_to_an_ended_task_is_unavailable() {
        let (commands, receiver) = mpsc::unbounded_channel();
        let (requests, _kept) = mpsc::unbounded_channel::<Request>();
        let simulation = TrailIDeviceLocationSimulation { id: 1, commands, requests: requests.downgrade() };
        drop(receiver);
        let outcome = command(&simulation, |reply| LocationCommand::Clear { reply });
        assert_eq!(outcome.unwrap_err().0, "unavailable");
    }
}
