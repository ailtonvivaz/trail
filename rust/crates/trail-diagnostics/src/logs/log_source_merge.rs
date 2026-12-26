//! Puts a React Native app's JavaScript entries next to the platform's.
//!
//! Trail never invents chronology: two lists are interleaved by time only when every entry in
//! both carries a full date (iOS `log show` does; Android `logcat` omits the year and the guest
//! time zone). Otherwise the JavaScript entries follow the system ones, each list in its order.

use crate::logs::{LogEntry, LogFollowLimits, LogFollowProviderSubscription};
use crate::subscription::Subscription;
use chrono::{DateTime, Local};
use std::sync::{Arc, Mutex};
use std::time::SystemTime;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, TrailResult, event_stream};
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Tools, "react-native");

pub struct LogSourceMerge;

impl LogSourceMerge {
    /// The timestamp written on JavaScript entries: the same shape `log show` uses, so every
    /// surface reads both sources alike.
    pub fn timestamp(date: SystemTime) -> String {
        DateTime::<Local>::from(date).format("%Y-%m-%d %H:%M:%S%.6f%z").to_string()
    }

    /// A full date, or `None` when the timestamp lacks a year or a zone.
    pub fn date(timestamp: Option<&str>) -> Option<SystemTime> {
        DateTime::parse_from_str(timestamp?, "%Y-%m-%d %H:%M:%S%.f%z").ok().map(SystemTime::from)
    }

    pub fn merge(system: Vec<LogEntry>, javascript: Vec<LogEntry>) -> Vec<LogEntry> {
        if system.is_empty() {
            return javascript;
        }
        if javascript.is_empty() {
            return system;
        }
        let dates = |entries: &[LogEntry]| -> Option<Vec<SystemTime>> {
            entries.iter().map(|entry| Self::date(entry.source_timestamp.as_deref())).collect()
        };
        let (Some(system_dates), Some(javascript_dates)) = (dates(&system), dates(&javascript)) else {
            let mut appended = system;
            appended.extend(javascript);
            return appended;
        };
        let mut merged = Vec::with_capacity(system.len() + javascript.len());
        let mut left = system.into_iter().zip(system_dates).peekable();
        let mut right = javascript.into_iter().zip(javascript_dates).peekable();
        while let (Some((_, system_date)), Some((_, javascript_date))) = (left.peek(), right.peek()) {
            // Ties keep the system entry first; each list's own order is never changed.
            let next = if javascript_date < system_date { right.next() } else { left.next() };
            merged.extend(next.map(|(entry, _)| entry));
        }
        merged.extend(left.map(|(entry, _)| entry));
        merged.extend(right.map(|(entry, _)| entry));
        merged
    }

    /// One live stream out of several, in arrival order. The first subscription is the one the
    /// read depends on: when it fails or ends, so does the merged stream. The others are best
    /// effort and end quietly (a React Native app can go away while the device keeps logging).
    pub fn follow(
        primary: LogFollowProviderSubscription,
        secondary: Vec<LogFollowProviderSubscription>,
    ) -> LogFollowProviderSubscription {
        let (sender, stream) = event_stream(Buffering::Newest(LogFollowLimits::MAXIMUM_BUFFERED_EVENTS));
        let (primary_events, primary_close) = primary.into_parts();
        let mut closers = vec![primary_close];
        let mut pumps = vec![OwnedTask::spawn(pump_primary(primary_events, sender.clone()))];
        for subscription in secondary {
            let (events, close) = subscription.into_parts();
            closers.push(close);
            pumps.push(OwnedTask::spawn(pump_secondary(events, sender.clone())));
        }
        let pumps = Arc::new(Mutex::new(pumps));
        Subscription::new(stream, move || {
            let pumps = pumps.clone();
            let closers = closers.clone();
            let sender = sender.clone();
            async move {
                // Dropping a pump cancels it.
                pumps.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clear();
                for close in closers {
                    close().await;
                }
                sender.finish();
            }
        })
    }
}

async fn pump_primary<T: Send + 'static>(mut events: EventStream<TrailResult<T>>, sender: EventSender<TrailResult<T>>) {
    while let Some(event) = events.next().await {
        let failed = event.is_err();
        sender.send(event);
        if failed {
            break;
        }
    }
    sender.finish();
}

async fn pump_secondary<T: Send + 'static>(
    mut events: EventStream<TrailResult<T>>,
    sender: EventSender<TrailResult<T>>,
) {
    while let Some(event) = events.next().await {
        match event {
            Ok(event) => {
                sender.send(Ok(event));
            }
            Err(error) => {
                LOG.debug("A secondary log source ended", &[("error", LogValue::error(&error))]);
                return;
            }
        }
    }
}
