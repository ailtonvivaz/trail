//! PEM: base64 of DER between `-----BEGIN <label>-----` and `-----END <label>-----`, in lines of
//! 64 characters joined by `\n`, with no line break after the last one.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;

const LINE_LENGTH: usize = 64;

pub(crate) fn encode(label: &str, der: &[u8]) -> String {
    let encoded = STANDARD.encode(der);
    let mut lines = Vec::with_capacity(encoded.len() / LINE_LENGTH + 3);
    lines.push(format!("-----BEGIN {label}-----"));
    let mut rest = encoded.as_str();
    while !rest.is_empty() {
        let (line, after) = rest.split_at(rest.len().min(LINE_LENGTH));
        lines.push(line.to_owned());
        rest = after;
    }
    lines.push(format!("-----END {label}-----"));
    lines.join("\n")
}

/// The label and DER of a PEM document holding exactly one block.
pub(crate) fn decode(text: &str) -> Option<(String, Vec<u8>)> {
    let mut lines = text.trim().lines().map(str::trim_end);
    let first = lines.next()?;
    let label = first.strip_prefix("-----BEGIN ")?.strip_suffix("-----")?;
    let mut body = String::new();
    let mut ended = false;
    for line in lines {
        if ended {
            return None;
        }
        if let Some(end) = line.strip_prefix("-----END ") {
            if end.strip_suffix("-----")? != label {
                return None;
            }
            ended = true;
            continue;
        }
        if line.len() > LINE_LENGTH {
            return None;
        }
        body.push_str(line);
    }
    if !ended {
        return None;
    }
    let der = STANDARD.decode(body).ok()?;
    Some((label.to_owned(), der))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines_are_64_characters_and_the_document_round_trips() {
        let der: Vec<u8> = (0..100).collect();
        let text = encode("CERTIFICATE", &der);
        let lines: Vec<&str> = text.split('\n').collect();
        assert_eq!(lines[0], "-----BEGIN CERTIFICATE-----");
        assert_eq!(lines[1].len(), 64);
        assert_eq!(lines.last(), Some(&"-----END CERTIFICATE-----"));
        assert!(!text.ends_with('\n'));
        assert_eq!(decode(&text), Some(("CERTIFICATE".to_owned(), der)));
        assert_eq!(decode("-----BEGIN A-----\nAAAA\n-----END B-----"), None);
    }
}
