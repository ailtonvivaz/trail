//! Gives each finger of a live gesture the contact identifier a multi-touch digitizer report
//! carries, kept while the finger is down.

use std::collections::HashMap;
use std::ops::RangeInclusive;

/// Ten are enough for five fingers down and five that just lifted. Low on purpose: VoiceOver
/// ignores a contact above 18 (measured on the iOS 27.2 simulator), so the touch goes straight to
/// the app, which opens what it should only focus.
pub const DIGITIZER_CONTACT_RANGE: RangeInclusive<u8> = 1..=10;
/// How long a lifted identifier stays out of use, in nanoseconds; the joined contact was seen at
/// about 20 ms.
pub const DIGITIZER_CONTACT_REST_NANOSECONDS: u64 = 100_000_000;

/// A landing takes the lowest identifier that no finger down holds and that lifted at least the
/// rest time ago: one finger stays on 1, or takes 2 when it lands again at once. A person's finger
/// can lift and land within 20 ms, and with the same identifier the guest took both as one contact
/// that never lifted: the finger stayed down in the app with nothing on the screen (iOS Simulator).
/// A landing never waits for an identifier; it takes the next one.
///
/// Times are monotonic nanoseconds of the caller's clock.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DigitizerContactIdentifiers {
    assigned: HashMap<u8, u8>,
    lifted_at: HashMap<u8, u64>,
}

impl DigitizerContactIdentifiers {
    pub fn new() -> Self {
        Self::default()
    }

    /// The contact identifier of `finger` in the frame sent at `now`. One that lifts keeps its
    /// identifier for this frame and frees it after.
    pub fn identifier(&mut self, finger: u8, touching: bool, now: u64) -> u8 {
        let identifier = self
            .assigned
            .get(&finger)
            .copied()
            .unwrap_or_else(|| self.available(now));
        if touching {
            self.assigned.insert(finger, identifier);
        } else {
            self.assigned.remove(&finger);
            self.lifted_at.insert(identifier, now);
        }
        identifier
    }

    /// Forgets every finger (the gesture ended or was cut short); their identifiers count as lifted
    /// at `now`.
    pub fn release_all(&mut self, now: u64) {
        for (_, identifier) in self.assigned.drain() {
            self.lifted_at.insert(identifier, now);
        }
    }

    /// The lowest identifier free and rested at `now`; when every free one lifted too recently, the
    /// one that lifted longest ago.
    fn available(&self, now: u64) -> u8 {
        let free = || {
            DIGITIZER_CONTACT_RANGE.filter(|id| !self.assigned.values().any(|used| used == id))
        };
        let rested = free().find(|id| {
            self.lifted_at.get(id).is_none_or(|&lifted| {
                now.saturating_sub(lifted) >= DIGITIZER_CONTACT_REST_NANOSECONDS
            })
        });
        // A report carries at most five contacts, so some identifier is always free.
        rested
            .or_else(|| free().min_by_key(|id| self.lifted_at.get(id).copied().unwrap_or(now)))
            .unwrap_or(*DIGITIZER_CONTACT_RANGE.end())
    }
}
