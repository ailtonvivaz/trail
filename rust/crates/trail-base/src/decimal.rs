//! Numbers as text.

/// The shortest text that reads back as `value`: positional between `1e-4` and `1e16`, with no
/// `.0` on a whole number; scientific outside it, with a signed exponent of at least two digits.
pub fn shortest_decimal(value: f64) -> String {
    if value == 0.0 {
        return if value.is_sign_negative() { "-0".to_owned() } else { "0".to_owned() };
    }
    // `{:e}` gives the shortest round-trip digits: `-1.2345e16`, `5e-324`.
    let scientific = format!("{value:e}");
    let (mantissa, exponent) = scientific.split_once('e').unwrap_or((scientific.as_str(), "0"));
    let exponent: i32 = exponent.parse().unwrap_or(0);
    let (sign, mantissa) = match mantissa.strip_prefix('-') {
        Some(rest) => ("-", rest),
        None => ("", mantissa),
    };
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    if (-4..16).contains(&exponent) {
        let point = exponent + 1;
        let body = if point <= 0 {
            format!("0.{}{digits}", "0".repeat(point.unsigned_abs() as usize))
        } else if point as usize >= digits.len() {
            format!("{digits}{}", "0".repeat(point as usize - digits.len()))
        } else {
            let (whole, fraction) = digits.split_at(point as usize);
            format!("{whole}.{fraction}")
        };
        format!("{sign}{body}")
    } else {
        let exponent_sign = if exponent < 0 { '-' } else { '+' };
        let mantissa = if digits.len() > 1 { format!("{}.{}", &digits[..1], &digits[1..]) } else { digits };
        format!("{sign}{mantissa}e{exponent_sign}{:02}", exponent.unsigned_abs())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn doubles_take_their_shortest_form() {
        let cases: [(f64, &str); 19] = [
            (1.0, "1"),
            (30.5, "30.5"),
            (-1.0, "-1"),
            (0.1, "0.1"),
            (1e-5, "1e-05"),
            (0.0001, "0.0001"),
            (1e16, "1e+16"),
            (1e15, "1000000000000000"),
            (123_456_789.123, "123456789.123"),
            (1e300, "1e+300"),
            (0.000123, "0.000123"),
            (688.000_047_683_715_8, "688.0000476837158"),
            (33.333_333_333_333_336, "33.333333333333336"),
            (-0.0, "-0"),
            (5e-324, "5e-324"),
            (f64::MAX, "1.7976931348623157e+308"),
            (1e20, "1e+20"),
            (12_345_678_901_234_567.0, "1.2345678901234568e+16"),
            (0.300_000_000_000_000_04, "0.30000000000000004"),
        ];
        for (value, expected) in cases {
            assert_eq!(shortest_decimal(value), expected, "{value:?}");
        }
    }
}
