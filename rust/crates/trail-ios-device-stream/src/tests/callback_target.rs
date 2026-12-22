use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc;
use std::time::Duration;

use dispatch2::DispatchQueue;

use crate::native::IosDeviceCmioCallbackTarget;

fn counting(target: &IosDeviceCmioCallbackTarget, queue: &DispatchQueue, ran: &Arc<AtomicUsize>) {
    let ran = ran.clone();
    target.arm(queue, move || {
        ran.fetch_add(1, Ordering::SeqCst);
    });
}

#[test]
fn a_signal_runs_the_handler_on_the_drain_queue_not_on_the_signalling_thread() {
    let queue = DispatchQueue::new("test.cmio.target.drain", None);
    let target = IosDeviceCmioCallbackTarget::default();
    let (ran, runs) = mpsc::channel();
    let signalling = std::thread::current().id();
    target.arm(&queue, move || {
        // The receiver may be gone once the test has its first run.
        let _ = ran.send(std::thread::current().id());
    });
    target.signal();
    let handled = runs.recv_timeout(Duration::from_secs(30)).expect("the handler runs");
    queue.exec_sync(|| {});
    target.disarm();
    assert_ne!(handled, signalling);
}

#[test]
fn after_disarm_no_signal_reaches_the_handler() {
    let queue = DispatchQueue::new("test.cmio.target.disarm", None);
    let target = IosDeviceCmioCallbackTarget::default();
    let ran = Arc::new(AtomicUsize::new(0));
    counting(&target, &queue, &ran);
    target.disarm();
    queue.exec_sync(|| {});
    let baseline = ran.load(Ordering::SeqCst);
    for _ in 0..1_000 {
        target.signal();
    }
    queue.exec_sync(|| {});
    assert_eq!(ran.load(Ordering::SeqCst), baseline);
}

#[test]
fn signals_from_many_threads_while_disarming_and_rearming_never_crash_and_coalesce() {
    let queue = DispatchQueue::new("test.cmio.target.race", None);
    let target = IosDeviceCmioCallbackTarget::default();
    let ran = Arc::new(AtomicUsize::new(0));
    counting(&target, &queue, &ran);
    std::thread::scope(|scope| {
        for worker in 0..8 {
            let (target, queue, ran) = (&target, &queue, &ran);
            scope.spawn(move || {
                for index in 0..5_000 {
                    target.signal();
                    if worker == 0 && index % 500 == 0 {
                        counting(target, queue, ran);
                    }
                }
            });
        }
    });
    target.disarm();
    queue.exec_sync(|| {});
    assert!(ran.load(Ordering::SeqCst) < 8 * 5_000);
}
