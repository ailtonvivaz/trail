//! Reading a device while it is being changed.

use std::future::Future;
use std::time::Duration;

const ATTEMPTS: usize = 20;
const PAUSE: Duration = Duration::from_millis(100);

/// Repeats a read that met one of the device's own mutations in flight (`observation_stale`: an
/// input the screen is still answering, a point of a trip). It is not a reading to answer with, and
/// the same read a moment later is. Two seconds of stale reads go out as the last one's failure.
pub async fn read_past_mutations<Value, Failure, Reading>(
    is_stale: impl Fn(&Failure) -> bool,
    read: impl Fn() -> Reading,
) -> Result<Value, Failure>
where
    Reading: Future<Output = Result<Value, Failure>>,
{
    for _ in 1..ATTEMPTS {
        match read().await {
            Err(failure) if is_stale(&failure) => tokio::time::sleep(PAUSE).await,
            finished => return finished,
        }
    }
    read().await
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use super::*;

    #[tokio::test(start_paused = true)]
    async fn a_read_that_meets_a_mutation_is_read_again_and_any_other_failure_is_not() {
        let calls = Cell::new(0);
        let answering = |stale_reads: usize, answer: Result<i32, &'static str>| {
            calls.set(0);
            let calls = &calls;
            move || async move {
                calls.set(calls.get() + 1);
                if calls.get() <= stale_reads { Err("stale") } else { answer }
            }
        };
        let is_stale = |failure: &&str| *failure == "stale";

        assert_eq!((read_past_mutations(is_stale, answering(2, Ok(7))).await, calls.get()), (Ok(7), 3));
        assert_eq!((read_past_mutations(is_stale, answering(0, Err("gone"))).await, calls.get()), (Err("gone"), 1));
        assert_eq!((read_past_mutations(is_stale, answering(99, Ok(7))).await, calls.get()), (Err("stale"), ATTEMPTS));
    }
}
