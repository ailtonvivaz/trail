//! VoiceOver on a physical iPhone or iPad.
//!
//! - `state`, `enable` and `disable` go over the device's configuration actions.
//! - All 16 commands run as VoiceOver key chords through the Universal Control virtual keyboard
//!   ([`keys`]): the only host input VoiceOver reads on iOS 26.
//! - A cursor move to a point is a one-finger touch on iOS 27+; on iOS 26 host touches reach the
//!   app, not VoiceOver, so it is refused with `physical_unsupported` before any VoiceOver read (an
//!   element target is resolved from the tree first, so an unknown id answers `target_not_found`
//!   there).
//! - Speech, announcements and cursor are read from the log of VoiceOver's own process (one reader
//!   per connection generation). A command or point move returns what was said and where the cursor
//!   is after it without reading the tree: the receipt's cursor has the log's label, application and
//!   frame, and no element id. `read cursor` matches the tree by geometry and gives the id.
//! - Turning the reader on or off needs a confirmation (once per Session), and what the device had
//!   is written to the restore ledger BEFORE the change. A toggle that finds the reader already in
//!   the asked state changes nothing, so it asks and records nothing.

mod gestures;
mod keys;
mod receipt;
mod seams;
mod steps;
mod tool_provider;

pub(crate) use gestures::*;
pub(crate) use keys::*;
pub(crate) use receipt::*;
pub(crate) use seams::*;
