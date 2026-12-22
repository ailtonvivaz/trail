//! What every mapping needs: enum pairs, exact integers, dates and safe diagnostics.

use time::OffsetDateTime;
use trail_api as api;
use trail_base::{DevicePlatform, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;

/// A function turning one closed enum into another whose variants have the same names. The match
/// is exhaustive on the source, so a new variant does not compile until it is mapped.
macro_rules! same_variants {
    ($(#[$meta:meta])* $visibility:vis fn $name:ident($from:ty) -> $to:ty { $($variant:ident),+ $(,)? }) => {
        $(#[$meta])*
        $visibility fn $name(source: $from) -> $to {
            type From = $from;
            type To = $to;
            match source {
                $(From::$variant => To::$variant),+
            }
        }
    };
}
pub(crate) use same_variants;

pub fn device_platform(source: api::DevicePlatform) -> DevicePlatform {
    match source {
        api::DevicePlatform::Ios => DevicePlatform::Ios,
        api::DevicePlatform::Android => DevicePlatform::Android,
    }
}

same_variants!(pub fn device_platform_wire(DevicePlatform) -> api::DevicePlatform { Ios, Android });

fn unrepresentable(field: &str) -> TrailError {
    TrailError::new(
        TrailErrorCode::Internal,
        "Output provenance is not representable on this host.",
    )
    .detail("field", field)
}

/// A counter as the contract's signed integer, refusing one that does not fit.
pub fn exact_int64(source: u64, field: &str) -> TrailResult<i64> {
    i64::try_from(source).map_err(|_| unrepresentable(field))
}

/// The contract has one signed 64-bit integer, so this is [`exact_int64`] under the name the
/// narrower fields are written with.
pub fn exact_int(source: u64, field: &str) -> TrailResult<i64> {
    exact_int64(source, field)
}

/// A counter that saturates instead of failing.
pub(crate) fn clamped<T: TryInto<i64>>(source: T) -> i64 {
    source.try_into().unwrap_or(i64::MAX)
}

pub(crate) fn milliseconds(date: OffsetDateTime) -> i64 {
    let nanoseconds = date.unix_timestamp_nanos();
    // Half away from zero.
    let rounded = (nanoseconds + nanoseconds.signum() * 500_000) / 1_000_000;
    i64::try_from(rounded).unwrap_or(if rounded < 0 { i64::MIN } else { i64::MAX })
}

pub fn diagnostic(source: &SafeDiagnostic) -> api::SafeDiagnostic {
    api::SafeDiagnostic {
        code: source.code.clone(),
        message: source.message.clone(),
        fields: (!source.fields.is_empty()).then(|| {
            source
                .fields
                .iter()
                .map(|field| api::ErrorDetail {
                    key: field.key.clone(),
                    value: field.value.clone(),
                })
                .collect()
        }),
    }
}

/// A date as the contract writes one: UTC to the whole second.
pub fn wire_date(date: OffsetDateTime) -> String {
    let date = date.to_offset(time::UtcOffset::UTC);
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        date.year(),
        u8::from(date.month()),
        date.day(),
        date.hour(),
        date.minute(),
        date.second()
    )
}
