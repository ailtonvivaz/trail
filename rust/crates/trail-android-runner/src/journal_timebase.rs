//! Maps the Runner's journal, stamped with Android's elapsed realtime, to the host's clock.
//!
//! The device's wall clock may be set independently of the host recording the video. Their
//! relationship is sampled on each read, but the first projection of each mark is kept, so a later
//! timing update never moves its start or changes its duration.

use std::collections::HashMap;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::protocol::{AndroidRunnerJournalBatch, AndroidRunnerPrivateProtocolError, AndroidRunnerScreenReaderEvents};

#[derive(Debug, Default)]
pub(crate) struct AndroidRunnerJournalTimebase {
    starts: HashMap<u64, i64>,
}

const CAPACITY: u64 = 512;

impl AndroidRunnerJournalTimebase {
    pub(crate) fn map(
        &mut self,
        batch: AndroidRunnerJournalBatch,
        host_time: SystemTime,
    ) -> Result<AndroidRunnerScreenReaderEvents, AndroidRunnerPrivateProtocolError> {
        let malformed = || AndroidRunnerPrivateProtocolError::MalformedFrame;
        let since_epoch = host_time.duration_since(UNIX_EPOCH).map_err(|_| malformed())?;
        let host_ms = i64::try_from((since_epoch.as_nanos() + 500_000) / 1_000_000).map_err(|_| malformed())?;
        let elapsed = batch.elapsed_realtime_ms;
        if elapsed < 0 || elapsed > host_ms || batch.entries.len() as u64 > CAPACITY {
            return Err(malformed());
        }

        let oldest_excluded = batch.next.saturating_sub(CAPACITY);
        let mut previous = oldest_excluded;
        let mut entries = batch.entries;
        for entry in &mut entries {
            let playback = entry.start_time_ms.unwrap_or(entry.time_ms);
            let end = entry.end_time_ms.unwrap_or(playback);
            if !(entry.mark > previous
                && entry.mark <= batch.next
                && entry.time_ms >= 0
                && entry.time_ms <= playback
                && playback <= end
                && end <= elapsed)
            {
                return Err(malformed());
            }
            previous = entry.mark;
            let time = entry.time_ms;
            let start = self.starts.get(&entry.mark).copied().unwrap_or_else(|| host_ms - (elapsed - time));
            entry.time_ms = start;
            if let Some(playback) = entry.start_time_ms {
                entry.start_time_ms = Some(start.checked_add(playback - time).ok_or_else(malformed)?);
            }
            if let Some(end) = entry.end_time_ms {
                entry.end_time_ms = Some(start.checked_add(end - time).ok_or_else(malformed)?);
            }
        }
        for entry in &entries {
            self.starts.insert(entry.mark, entry.time_ms);
        }
        if self.starts.len() as u64 > CAPACITY {
            self.starts.retain(|&mark, _| mark > oldest_excluded && mark <= batch.next);
        }
        Ok(AndroidRunnerScreenReaderEvents {
            runner_instance_id: batch.runner_instance_id,
            entries,
            next: batch.next,
            focus: batch.focus,
        })
    }
}

#[cfg(test)]
mod tests;
