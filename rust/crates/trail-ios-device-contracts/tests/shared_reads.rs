use crate::support;

use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;

use support::FakeServices;
use tokio::sync::watch;
use trail_base::capability_of;
use trail_ios_device_contracts::*;

async fn wait_until(condition: impl Fn() -> bool) {
    let reached = tokio::time::timeout(Duration::from_secs(5), async {
        while !condition() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    });
    reached.await.expect("condition never held");
}

/// A reading that answers its own ordinal once the gate opens.
fn read(
    reads: &Arc<AtomicUsize>,
    gate: &watch::Receiver<bool>,
) -> impl Future<Output = Result<usize, IosDeviceServiceFailure>> + Send + 'static {
    let reads = reads.clone();
    let mut gate = gate.clone();
    async move {
        let count = reads.fetch_add(1, Ordering::SeqCst) + 1;
        gate.wait_for(|open| *open).await.unwrap();
        Ok(count)
    }
}

fn start(
    flight: &Arc<IosDeviceSingleFlight<usize>>,
    epoch: u64,
    reading: impl Future<Output = Result<usize, IosDeviceServiceFailure>> + Send + 'static,
) -> tokio::task::JoinHandle<(usize, bool)> {
    let flight = flight.clone();
    tokio::spawn(async move { flight.run(epoch, reading).await.unwrap() })
}

#[tokio::test]
async fn callers_that_arrive_while_a_reading_runs_share_it_and_a_later_one_reads_again() {
    let flight = Arc::new(IosDeviceSingleFlight::<usize>::new());
    let (open, gate) = watch::channel(false);
    let reads = Arc::new(AtomicUsize::new(0));
    let first = start(&flight, 0, read(&reads, &gate));
    wait_until(|| reads.load(Ordering::SeqCst) == 1).await;
    let second = start(&flight, 0, read(&reads, &gate));
    let third = start(&flight, 0, read(&reads, &gate));
    // The gate opens once both later callers joined the running reading, never after a fixed delay.
    wait_until(|| flight.joined_callers_for_testing() == 2).await;
    open.send(true).unwrap();
    let results = [first.await.unwrap(), second.await.unwrap(), third.await.unwrap()];
    assert_eq!(results.map(|result| result.0), [1, 1, 1]);
    assert_eq!(results.iter().filter(|result| result.1).count(), 2);
    assert_eq!(reads.load(Ordering::SeqCst), 1);

    assert_eq!(flight.run(0, async { Ok(7) }).await, Ok((7, false)));
}

#[tokio::test]
async fn a_reading_that_began_before_a_change_is_not_shared_after_it() {
    let flight = Arc::new(IosDeviceSingleFlight::<usize>::new());
    let (open, gate) = watch::channel(false);
    let reads = Arc::new(AtomicUsize::new(0));
    let before = start(&flight, 0, read(&reads, &gate));
    wait_until(|| reads.load(Ordering::SeqCst) == 1).await;
    let after = start(&flight, 1, read(&reads, &gate));
    wait_until(|| reads.load(Ordering::SeqCst) == 2).await;
    open.send(true).unwrap();
    assert_eq!(before.await.unwrap(), (1, false));
    assert_eq!(after.await.unwrap(), (2, false));
}

#[tokio::test]
async fn a_reading_that_trail_changed_the_device_under_is_made_again() {
    let base = Arc::new(FakeServices::default());
    let reads = Arc::new(IosDeviceSharedReads::new(base.clone(), "TESTSERIAL01"));
    let (open, gate) = watch::channel(false);
    let (closed_app, opened_app) = (IosDeviceForegroundProcess::new(10), IosDeviceForegroundProcess::new(12));
    {
        let mut device = base.0.lock().unwrap();
        device.foreground_processes = vec![closed_app];
        device.foreground_gate = Some(gate);
    }
    let reader = reads.clone();
    let reading = tokio::spawn(async move { reader.foreground_processes().await.unwrap() });
    wait_until(|| base.0.lock().unwrap().foreground_readings_started == 1).await;

    base.0.lock().unwrap().foreground_processes = vec![opened_app.clone()];
    reads.launch_app("com.example.app", &[], &HashMap::new(), true).await.unwrap();
    open.send(true).unwrap();

    assert_eq!(reading.await.unwrap(), vec![opened_app]);
    assert_eq!(reads.read_count(IosDeviceReadKind::ForegroundProcesses), 2);
}

#[tokio::test]
async fn a_foreground_reading_with_other_application_processes_signals_a_change() {
    let base = Arc::new(FakeServices::default());
    let reads = IosDeviceSharedReads::new(base.clone(), "00008150-001A2B3C4D5E6F70");
    let mut changes = reads.application_process_changes();
    let listed = |processes: Vec<IosDeviceForegroundProcess>| base.0.lock().unwrap().foreground_processes = processes;
    listed(vec![IosDeviceForegroundProcess::new(10)]);
    reads.foreground_processes().await.unwrap();
    // Same set, and a non-application process: no change.
    let mut service = IosDeviceForegroundProcess::new(11);
    service.is_application = false;
    listed(vec![IosDeviceForegroundProcess::new(10), service]);
    reads.foreground_processes().await.unwrap();
    listed(vec![IosDeviceForegroundProcess::new(12)]);
    reads.foreground_processes().await.unwrap();
    reads.finish();
    let mut signals = 0;
    while changes.next().await.is_some() {
        signals += 1;
    }
    assert_eq!(signals, 1);
    assert_eq!(reads.read_count(IosDeviceReadKind::ForegroundProcesses), 3);
}

#[test]
fn casts_to_other_service_traits_see_the_generation_under_the_shared_reader() {
    let base: Arc<dyn IosDeviceServices> = Arc::new(FakeServices::default());
    let reads: Arc<dyn IosDeviceServices> = Arc::new(IosDeviceSharedReads::new(base, "x"));
    assert!(capability_of::<dyn IosCoreDeviceInvoking, _>(&IosDeviceSharedReads::base_of(&reads)).is_some());
    assert!(capability_of::<dyn IosCoreDeviceInvoking, _>(&reads).is_none());
}
