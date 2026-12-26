use std::time::Duration;

use trail_base::monotonic_deadline;

#[test]
fn a_deadline_on_the_runtime_clock() {
    let cases = [
        (Duration::from_millis(100), 7, 100_000_007),
        (Duration::from_secs(5), 0, 5_000_000_000),
        (Duration::ZERO, 42, 42),
        (Duration::from_secs(i64::MAX.unsigned_abs()), 0, u64::MAX),
        (Duration::from_secs(1), u64::MAX - 1, u64::MAX),
    ];
    for (timeout, now, expected) in cases {
        assert_eq!(monotonic_deadline(timeout, now), expected, "{timeout:?} from {now}");
    }
}
