//! PEM documents in the one shape Trail writes them: the label lines, base64 in lines of 64
//! characters, `\n` between lines and no newline after the last.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;

/// One decoded PEM block.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct PemDocument {
    pub(crate) label: String,
    pub(crate) der: Vec<u8>,
}

pub(crate) fn encode(label: &str, der: &[u8]) -> String {
    let body = STANDARD.encode(der);
    let mut lines = Vec::with_capacity(body.len() / 64 + 2);
    lines.push(format!("-----BEGIN {label}-----"));
    let bytes = body.as_bytes();
    for chunk in bytes.chunks(64) {
        lines.push(String::from_utf8_lossy(chunk).into_owned());
    }
    lines.push(format!("-----END {label}-----"));
    lines.join("\n")
}

/// The first PEM block in `text`. Whitespace inside the base64 body is ignored.
pub(crate) fn decode(text: &str) -> Option<PemDocument> {
    let begin = text.find("-----BEGIN ")?;
    let after_begin = &text[begin + "-----BEGIN ".len()..];
    let label_end = after_begin.find("-----")?;
    let label = &after_begin[..label_end];
    let body_start = &after_begin[label_end + "-----".len()..];
    let end_marker = format!("-----END {label}-----");
    let body_end = body_start.find(&end_marker)?;
    let body: String = body_start[..body_end].chars().filter(|character| !character.is_whitespace()).collect();
    let der = STANDARD.decode(body).ok()?;
    Some(PemDocument { label: label.to_owned(), der })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trips_with_64_character_lines_and_no_final_newline() {
        let der: Vec<u8> = (0..=200).collect();
        let pem = encode("CERTIFICATE", &der);
        assert!(pem.starts_with("-----BEGIN CERTIFICATE-----\n"));
        assert!(pem.ends_with("\n-----END CERTIFICATE-----"));
        assert!(pem.lines().all(|line| line.len() <= 64 || line.starts_with("-----")));
        assert_eq!(decode(&pem), Some(PemDocument { label: "CERTIFICATE".into(), der: der.clone() }));
        assert_eq!(decode(&pem.replace('\n', "\r\n")).unwrap().der, der);
        assert_eq!(decode("no pem here"), None);
    }
}
