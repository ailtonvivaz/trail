//! How numbers are written where encoded size or bytes matter.

use serde::Serializer;

/// An integral double is written without a fraction (`100`, not `100.0`), as every Trail client
/// writes it.
pub(crate) fn number<S: Serializer>(value: &f64, serializer: S) -> Result<S::Ok, S::Error> {
    if value.fract() == 0.0 && value.abs() < 9.0e15 {
        serializer.serialize_i64(*value as i64)
    } else {
        serializer.serialize_f64(*value)
    }
}
