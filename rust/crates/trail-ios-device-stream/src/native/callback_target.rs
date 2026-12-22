use std::sync::{Mutex, MutexGuard, PoisonError};

use block2::RcBlock;
use dispatch2::{_dispatch_source_type_data_add, DispatchObject, DispatchQueue, DispatchRetained, DispatchSource};

/// What CoreMediaIO's queue-altered callback reaches through its refcon.
///
/// The callback runs on a CoreMediaIO-owned thread with a small stack, so `signal` does the least
/// possible: one lock round-trip and one data-add on a dispatch source, which coalesces bursts and
/// allocates nothing.
///
/// The target outlives every callback: the stream keeps the refcon retained until it is dropped and
/// only disarms it on close, so a callback racing a close lands on a live, inert object.
#[derive(Default)]
pub(crate) struct IosDeviceCmioCallbackTarget {
    source: Mutex<Option<DispatchRetained<DispatchSource>>>,
}

impl IosDeviceCmioCallbackTarget {
    fn lock(&self) -> MutexGuard<'_, Option<DispatchRetained<DispatchSource>>> {
        // The slot is replaced whole.
        self.source.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts forwarding signals: `handler` runs on `queue`, serially, once per burst of signals.
    /// Signals that arrived before are not lost: one drain is requested right away.
    pub(crate) fn arm(&self, queue: &DispatchQueue, handler: impl Fn() + Send + Sync + 'static) {
        let kind = (&raw const _dispatch_source_type_data_add).cast_mut();
        // SAFETY: a data-add source takes no handle and no mask; the queue is alive.
        let source = unsafe { DispatchSource::new(kind, 0, 0, Some(queue)) };
        let block = RcBlock::new(handler);
        // SAFETY: the source copies the block, so it may be released after this call.
        unsafe { source.set_event_handler_with_block(RcBlock::as_ptr(&block)) };
        let previous = self.lock().replace(source.clone());
        if let Some(previous) = previous {
            previous.cancel();
        }
        source.activate();
        source.merge_data(1);
    }

    /// Called from the CoreMediaIO callback thread. After `disarm` it is a no-op.
    pub(crate) fn signal(&self) {
        let current = self.lock().clone();
        if let Some(current) = current {
            current.merge_data(1);
        }
    }

    /// Stops forwarding for good. A drain already queued may still run once, and it must check its
    /// owner's own closed state.
    pub(crate) fn disarm(&self) {
        let previous = self.lock().take();
        if let Some(previous) = previous {
            previous.cancel();
        }
    }
}
