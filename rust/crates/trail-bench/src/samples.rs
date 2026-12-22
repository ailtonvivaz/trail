//! One line of JSON per measurement, the same for every implementation measured.

use serde_json::json;
use std::time::{Duration, Instant};

/// Microseconds, one per operation.
#[derive(Default)]
pub struct Samples(Vec<f64>);

impl Samples {
    pub fn push(&mut self, elapsed: Duration) {
        self.0.push(elapsed.as_secs_f64() * 1e6);
    }

    pub fn len(&self) -> usize {
        self.0.len()
    }

    /// Prints the nearest-rank percentiles. `check` is what the operation produced, so a fast wrong
    /// answer shows.
    pub fn report(mut self, workload: &str, nodes: usize, check: &str) {
        if self.0.is_empty() {
            return;
        }
        self.0.sort_by(f64::total_cmp);
        let rank = |quantile: f64| {
            let position = (quantile * self.0.len() as f64).ceil() as usize;
            self.0[position.clamp(1, self.0.len()) - 1]
        };
        println!(
            "{}",
            json!({
                "side": "rust", "workload": workload, "nodes": nodes, "count": self.0.len(),
                "p50": rank(0.50), "p95": rank(0.95), "p99": rank(0.99), "check": check,
            })
        );
    }
}

/// Runs `body` for `budget` (at least 20 times), after a short warm-up.
pub fn measure<T>(workload: &str, nodes: usize, check: &str, budget: Duration, mut body: impl FnMut() -> T) {
    for _ in 0..3 {
        std::hint::black_box(body());
    }
    let mut samples = Samples::default();
    let started = Instant::now();
    while samples.len() < 20 || (started.elapsed() < budget && samples.len() < 200_000) {
        let began = Instant::now();
        std::hint::black_box(body());
        samples.push(began.elapsed());
    }
    samples.report(workload, nodes, check);
}
