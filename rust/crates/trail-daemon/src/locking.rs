//! Locks whose critical sections always leave their state whole.

use std::sync::{Mutex, MutexGuard, PoisonError};

/// The guard of `mutex`. Every critical section in this crate leaves its state consistent before it
/// can panic, so a lock poisoned by a panic elsewhere still guards valid state.
pub(crate) fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}
