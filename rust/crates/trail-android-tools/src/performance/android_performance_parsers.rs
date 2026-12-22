//! `/proc`, `dumpsys meminfo` and `dumpsys gfxinfo` text as measurements.

use crate::text::{is_newline, trim_blanks};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidCpuJiffySnapshot {
    pub process: u64,
    pub system: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidProcessPerformanceSnapshot {
    pub cpu: AndroidCpuJiffySnapshot,
    pub thread_count: Option<i64>,
    pub file_descriptor_count: Option<i64>,
    pub disk_read_bytes: Option<u64>,
    pub disk_written_bytes: Option<u64>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub struct AndroidMemoryMeasurement {
    pub total_pss_bytes: Option<u64>,
    pub java_heap_bytes: Option<u64>,
    pub native_heap_bytes: Option<u64>,
    pub graphics_bytes: Option<u64>,
    pub code_bytes: Option<u64>,
    pub stack_bytes: Option<u64>,
    pub system_bytes: Option<u64>,
}

impl AndroidMemoryMeasurement {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidFrameMeasurement {
    pub jank_percent: Option<f64>,
    pub dropped_frame_count: Option<i64>,
    pub total_frame_count: i64,
    pub p50_milliseconds: Option<f64>,
    pub p90_milliseconds: Option<f64>,
    pub p95_milliseconds: Option<f64>,
    pub p99_milliseconds: Option<f64>,
}

pub struct AndroidPerformanceParsers;

impl AndroidPerformanceParsers {
    pub fn process_jiffies(output: &str) -> Option<u64> {
        let (_, after_name) = output.rsplit_once(')')?;
        // After comm: index 0 is state (field 3). utime/field14 and stime/field15 therefore live
        // at indexes 11 and 12.
        let fields: Vec<&str> = after_name.split_whitespace().collect();
        if fields.len() <= 12 {
            return None;
        }
        fields[11].parse::<u64>().ok()?.checked_add(fields[12].parse().ok()?)
    }

    pub fn system_jiffies(output: &str) -> Option<u64> {
        let line = output.split(is_newline).find(|line| line.starts_with("cpu "))?;
        let mut values = line.split_whitespace().skip(1).peekable();
        values.peek()?;
        values.try_fold(0_u64, |total, value| total.checked_add(value.parse().ok()?))
    }

    pub fn snapshot(output: &str) -> Option<AndroidCpuJiffySnapshot> {
        let mut parts = output.split("@@@");
        let (process, system) = (parts.next()?, parts.next()?);
        Some(AndroidCpuJiffySnapshot {
            process: Self::process_jiffies(process)?,
            system: Self::system_jiffies(system)?,
        })
    }

    pub fn process_snapshot(output: &str) -> Option<AndroidProcessPerformanceSnapshot> {
        let parts: Vec<&str> = output.split("@@@").collect();
        if parts.len() < 5 {
            return None;
        }
        let cpu = Self::snapshot(&format!("{}@@@{}", parts[0], parts[1]))?;
        Some(AndroidProcessPerformanceSnapshot {
            cpu,
            thread_count: Self::first_integer("Threads:", parts[2]).and_then(Self::positive),
            file_descriptor_count: Self::leading_integer(parts[3]).and_then(|value| i64::try_from(value).ok()),
            disk_read_bytes: Self::first_integer("read_bytes:", parts[4]),
            disk_written_bytes: Self::first_integer("write_bytes:", parts[4]),
        })
    }

    pub fn cpu_percent(first: AndroidCpuJiffySnapshot, second: AndroidCpuJiffySnapshot) -> Option<f64> {
        if second.system <= first.system || second.process < first.process {
            return None;
        }
        let value = (100.0 * (second.process - first.process) as f64) / (second.system - first.system) as f64;
        (value.is_finite() && value >= 0.0).then(|| Self::single_decimal(value))
    }

    pub fn total_pss_bytes(output: &str) -> Option<u64> {
        Self::memory(output).total_pss_bytes
    }

    pub fn memory(output: &str) -> AndroidMemoryMeasurement {
        const SUMMARY: [&str; 6] =
            ["Java Heap:", "Native Heap:", "Graphics:", "Code:", "Stack:", "System:"];
        let mut total_pss = None;
        let mut fallback = None;
        let mut summary = [None; 6];
        for raw in output.split(is_newline) {
            let line = trim_blanks(raw);
            if let Some(rest) = line.strip_prefix("TOTAL PSS:") {
                total_pss = Self::leading_integer(rest);
                continue;
            }
            if fallback.is_none()
                && let Some(rest) = line.strip_prefix("TOTAL ")
            {
                fallback = Self::leading_integer(rest);
            }
            for (value, label) in summary.iter_mut().zip(SUMMARY) {
                *value = value.or_else(|| line.strip_prefix(label).and_then(Self::leading_integer));
            }
        }
        let bytes = |kilobytes: Option<u64>| kilobytes.and_then(|value| value.checked_mul(1024));
        let [java, native, graphics, code, stack, system] = summary.map(bytes);
        AndroidMemoryMeasurement {
            total_pss_bytes: bytes(total_pss.or(fallback).filter(|value| *value > 0)),
            java_heap_bytes: java,
            native_heap_bytes: native,
            graphics_bytes: graphics,
            code_bytes: code,
            stack_bytes: stack,
            system_bytes: system,
        }
    }

    pub fn frames(output: &str) -> Option<AndroidFrameMeasurement> {
        let total_frame_count = Self::first_integer("Total frames rendered:", output).and_then(Self::positive)?;
        let dropped_frame_count =
            Self::first_integer("Janky frames:", output).and_then(|value| i64::try_from(value).ok());
        let jank_percent = Self::first_decimal_in_parentheses("Janky frames:", output);
        if dropped_frame_count.is_some_and(|dropped| dropped > total_frame_count)
            || jank_percent.is_some_and(|jank| !jank.is_finite() || !(0.0..=100.0).contains(&jank))
        {
            return None;
        }
        Some(AndroidFrameMeasurement {
            jank_percent: jank_percent.map(Self::single_decimal),
            dropped_frame_count,
            total_frame_count,
            p50_milliseconds: Self::percentile(50, output),
            p90_milliseconds: Self::percentile(90, output),
            p95_milliseconds: Self::percentile(95, output),
            p99_milliseconds: Self::percentile(99, output),
        })
    }

    pub fn bytes_per_second(first: Option<u64>, second: Option<u64>, elapsed_nanoseconds: u64) -> Option<f64> {
        let delta = second?.checked_sub(first?)?;
        (elapsed_nanoseconds > 0).then(|| (delta as f64 * 1_000_000_000.0) / elapsed_nanoseconds as f64)
    }

    fn leading_integer(value: &str) -> Option<u64> {
        let token = value.split_whitespace().next()?;
        crate::crashes::leading_number(token).parse().ok()
    }

    fn first_integer(label: &str, output: &str) -> Option<u64> {
        output.split(is_newline).find_map(|raw| {
            let (_, after) = trim_blanks(raw).split_once(label)?;
            Self::leading_integer(after)
        })
    }

    fn first_decimal_in_parentheses(label: &str, output: &str) -> Option<f64> {
        let value = output.split(is_newline).filter(|line| line.contains(label)).find_map(|line| {
            let after = &line[line.rfind('(')? + 1..];
            after.split_once('%').map(|(value, _)| value)
        })?;
        trim_blanks(value).parse().ok()
    }

    fn percentile(percentile: u8, output: &str) -> Option<f64> {
        Self::first_integer(&format!("{percentile}th percentile:"), output)
            .filter(|value| *value > 0)
            .map(|value| value as f64)
    }

    fn positive(value: u64) -> Option<i64> {
        i64::try_from(value).ok().filter(|value| *value > 0)
    }

    fn single_decimal(value: f64) -> f64 {
        (value * 10.0).round() / 10.0
    }
}
