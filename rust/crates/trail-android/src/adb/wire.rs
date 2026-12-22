//! The smart-socket protocol the adb client speaks to the adb server (`adb/SERVICES.TXT`).
//!
//! A request is the service name prefixed by its length as four hex digits. The server answers
//! `OKAY`, or `FAIL` followed by a length-prefixed reason. Some services (`host:version`,
//! `host:track-devices-l`) then send length-prefixed payloads; others (`shell:`) switch the
//! socket to a raw byte stream.

/// Four hex digits cap a request or payload at 0xFFFF bytes.
pub const MAXIMUM_PAYLOAD_BYTES: usize = 0xFFFF;

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AdbServerError {
    /// Nothing listens on the adb server port, or the connection was refused.
    #[error("no adb server on port {port}")]
    ServerUnavailable { port: u16 },
    /// The server answered `FAIL` with this reason (for example `device unauthorized.`).
    #[error("adb {service} failed: {reason}")]
    Failed { service: String, reason: String },
    #[error("adb protocol violation: {detail}")]
    ProtocolViolation { detail: String },
    #[error("invalid adb request: {service}")]
    InvalidRequest { service: String },
    #[error("adb output exceeded {limit} bytes")]
    OutputLimitExceeded { limit: usize },
    #[error("adb {service} timed out")]
    TimedOut { service: String },
    /// The server closed the socket before the exchange completed.
    #[error("adb closed the connection during {service}")]
    Closed { service: String },
}

impl AdbServerError {
    /// The same error with `service` replaced by `label` wherever it names it: for a service
    /// whose request text carries a secret.
    pub(crate) fn naming(mut self, service: &str, label: &str) -> Self {
        match &mut self {
            Self::Failed { service: named, .. }
            | Self::InvalidRequest { service: named }
            | Self::TimedOut { service: named }
            | Self::Closed { service: named } => {
                if named == service {
                    *named = label.to_owned();
                }
            }
            Self::ServerUnavailable { .. } | Self::ProtocolViolation { .. } | Self::OutputLimitExceeded { .. } => {}
        }
        self
    }

    pub(crate) fn protocol(detail: &str) -> Self {
        Self::ProtocolViolation { detail: detail.to_owned() }
    }
}

pub fn encode_request(service: &str) -> Result<Vec<u8>, AdbServerError> {
    if service.is_empty() || service.len() > MAXIMUM_PAYLOAD_BYTES {
        return Err(AdbServerError::InvalidRequest { service: service.to_owned() });
    }
    let mut request = format!("{:04x}", service.len()).into_bytes();
    request.extend_from_slice(service.as_bytes());
    Ok(request)
}

/// Parses four ASCII hex digits. `None` when there are not four or any is not a hex digit.
pub fn decode_length(bytes: &[u8]) -> Option<usize> {
    if bytes.len() != 4 {
        return None;
    }
    bytes.iter().try_fold(0usize, |value, &byte| Some(value * 16 + char::from(byte).to_digit(16)? as usize))
}

/// Incremental decoder of length-prefixed payloads (`%04x` + bytes), as `host:track-devices-l`
/// streams them. Partial units stay buffered until complete.
#[derive(Debug, Default)]
pub struct LengthPrefixedDecoder {
    buffer: Vec<u8>,
}

impl LengthPrefixedDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn buffered_byte_count(&self) -> usize {
        self.buffer.len()
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<Vec<u8>>, AdbServerError> {
        self.buffer.extend_from_slice(bytes);
        let mut payloads = Vec::new();
        let mut start = 0;
        while self.buffer.len() - start >= 4 {
            let length = decode_length(&self.buffer[start..start + 4])
                .ok_or_else(|| AdbServerError::protocol("invalid length prefix"))?;
            let end = start + 4 + length;
            if self.buffer.len() < end {
                break;
            }
            payloads.push(self.buffer[start + 4..end].to_vec());
            start = end;
        }
        self.buffer.drain(..start);
        Ok(payloads)
    }
}
