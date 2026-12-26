//! Turns the library's log channel events into the provider's bounded event stream.
//!
//! [`IosDeviceLogFollowPump::handle`] is called on the generation's thread and never blocks. When
//! the consumer is too slow the buffer drops the newest events and the loss is counted and told as
//! one drop event as soon as there is room again, so a gap is never silent. Drops the library itself
//! reported and undecodable packets are told the same way, before the entries of the batch that
//! carried the counts.
//!
//! Every entry it maps also goes into the generation's log ring, so a later backfill sees what an
//! open follow saw even when the consumer was too slow to take it.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use trail_base::{DeviceId, EventSender, TrailResult, Yielded};
use trail_diagnostics::{LogFollowDrop, LogFollowDropReason, LogFollowProviderEvent};
use trail_ios_device_contracts::{IosDeviceChannelEvent, IosDeviceLogBatch, IosDeviceServiceFailure};
use trail_logging::LogValue;

use crate::{IosDeviceLogRecordMapper, IosDeviceLogRing, IosDeviceLogRingItem, IosDeviceLogsErrors, IosDeviceToolsLog};

pub struct IosDeviceLogFollowPump {
    emitter: Mutex<Emitter>,
    ring: Option<Arc<IosDeviceLogRing>>,
}

impl IosDeviceLogFollowPump {
    pub fn new(
        events: EventSender<TrailResult<LogFollowProviderEvent>>,
        device_id: DeviceId,
        ring: Option<Arc<IosDeviceLogRing>>,
    ) -> Self {
        Self { emitter: Mutex::new(Emitter { events, device_id, pending_overflow: 0, finished: false }), ring }
    }

    fn emitter(&self) -> MutexGuard<'_, Emitter> {
        self.emitter.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn handle(&self, event: IosDeviceChannelEvent) {
        let mut emitter = self.emitter();
        match event {
            IosDeviceChannelEvent::Element(data) => {
                let items = emitter.emit_batch(&data);
                if let Some(ring) = &self.ring {
                    ring.append(items);
                }
            }
            IosDeviceChannelEvent::Ended(failure) => emitter.finish(failure.as_ref()),
            IosDeviceChannelEvent::Issue(detail) => {
                IosDeviceToolsLog::LOGS.debug("log channel issue", &[("detail", LogValue::private(detail))]);
            }
        }
    }

    /// Ends the stream (the consumer closed it). Idempotent.
    pub fn finish(&self) {
        self.emitter().finish(None);
    }
}

struct Emitter {
    events: EventSender<TrailResult<LogFollowProviderEvent>>,
    device_id: DeviceId,
    pending_overflow: i64,
    finished: bool,
}

impl Emitter {
    /// Tells the batch to the consumer and returns the entries it mapped, for the ring. A finished
    /// emitter maps nothing: the follow is over and so is its feed.
    fn emit_batch(&mut self, data: &[u8]) -> Vec<IosDeviceLogRingItem> {
        if self.finished {
            return Vec::new();
        }
        let batch = match IosDeviceLogBatch::decode(data) {
            Ok(batch) => batch,
            Err(error) => {
                IosDeviceToolsLog::LOGS
                    .debug("a device log batch could not be decoded", &[("error", LogValue::error(&error))]);
                self.emit_drop(1, LogFollowDropReason::MalformedSourceLine);
                return Vec::new();
            }
        };
        if batch.dropped > 0 {
            self.emit_drop(batch.dropped, LogFollowDropReason::BufferOverflow);
        }
        if batch.malformed > 0 {
            self.emit_drop(batch.malformed, LogFollowDropReason::MalformedSourceLine);
        }
        batch
            .entries
            .iter()
            .map(|record| {
                let entry = IosDeviceLogRecordMapper::entry(record);
                self.emit(LogFollowProviderEvent::Entry(entry.clone()));
                IosDeviceLogRingItem { pid: record.pid, process_path: Some(record.process_path.clone()), entry }
            })
            .collect()
    }

    fn finish(&mut self, failure: Option<&IosDeviceServiceFailure>) {
        if self.finished {
            return;
        }
        self.flush_overflow(true);
        self.finished = true;
        match failure {
            Some(failure) => {
                self.events.fail(IosDeviceLogsErrors::trail_error(failure, "log follow", &self.device_id));
            }
            None => self.events.finish(),
        }
    }

    fn drop_event(count: i64, reason: LogFollowDropReason) -> Option<LogFollowProviderEvent> {
        match LogFollowDrop::new(count, reason) {
            Ok(drop) => Some(LogFollowProviderEvent::Dropped(drop)),
            Err(error) => {
                IosDeviceToolsLog::LOGS
                    .debug("a log follow drop could not be told", &[("error", LogValue::error(&error))]);
                None
            }
        }
    }

    fn emit_drop(&mut self, count: i64, reason: LogFollowDropReason) {
        if let Some(event) = Self::drop_event(count, reason) {
            self.emit(event);
        }
    }

    fn emit(&mut self, event: LogFollowProviderEvent) {
        if self.finished {
            return;
        }
        self.flush_overflow(false);
        match self.events.send(Ok(event)) {
            Yielded::Enqueued => {}
            Yielded::Dropped(_) => self.pending_overflow = self.pending_overflow.saturating_add(1),
            Yielded::Terminated(_) => self.finished = true,
        }
    }

    /// Tells the entries the full buffer dropped, once there is room for the notice.
    fn flush_overflow(&mut self, force: bool) {
        if self.pending_overflow <= 0 {
            return;
        }
        let Some(event) = Self::drop_event(self.pending_overflow, LogFollowDropReason::BufferOverflow) else {
            return;
        };
        match self.events.send(Ok(event)) {
            Yielded::Enqueued => self.pending_overflow = 0,
            Yielded::Dropped(_) => {
                if force {
                    IosDeviceToolsLog::LOGS.debug(
                        "the final log overflow notice did not fit the buffer",
                        &[("count", LogValue::public(self.pending_overflow))],
                    );
                }
            }
            Yielded::Terminated(_) => self.finished = true,
        }
    }
}
