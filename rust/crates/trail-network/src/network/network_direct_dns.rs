//! Direct UDP A-record DNS resolution shared by the network sharing and capture proxies.
//!
//! Sending a plain UDP query to the host's configured nameservers bypasses the OS resolver cache,
//! which can keep stale public addresses after a VPN reconnects.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::Path;
use std::time::Duration;

use tokio::net::UdpSocket;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "network-sharing");

pub const DEFAULT_RESOLV_CONF_PATH: &str = "/etc/resolv.conf";
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Nameserver {
    pub host: String,
    pub port: u16,
}

impl Nameserver {
    pub fn new(host: impl Into<String>) -> Self {
        Self { host: host.into(), port: 53 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AddressClassification {
    Local,
    Private,
    Public,
}

impl AddressClassification {
    pub const ALL: [Self; 3] = [Self::Local, Self::Private, Self::Public];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Local => "local",
            Self::Private => "private",
            Self::Public => "public",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ResolutionSource {
    DirectDns,
    SystemFallback,
}

impl ResolutionSource {
    pub const ALL: [Self; 2] = [Self::DirectDns, Self::SystemFallback];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DirectDns => "direct_dns",
            Self::SystemFallback => "system_fallback",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DnsDecodeError {
    Truncated,
    MismatchedTransactionId,
    NotAResponse,
    ErrorResponse { rcode: u8 },
    TruncatedMessage,
    InvalidLabel,
    InvalidPointer,
    PointerLoop,
}

impl fmt::Display for DnsDecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for DnsDecodeError {}

/// The IPv4 nameservers of a `resolv.conf`, in order, without comments, other entries or
/// duplicates.
pub fn parse_resolv_conf(text: &str) -> Vec<Nameserver> {
    let mut result = Vec::new();
    let mut seen = HashSet::new();
    for raw_line in text.split(['\n', '\r', '\u{0B}', '\u{0C}', '\u{85}', '\u{2028}', '\u{2029}']) {
        let line = raw_line.split(['#', ';']).next().unwrap_or_default();
        let mut parts = line.split([' ', '\t']).filter(|part| !part.is_empty());
        let (Some("nameserver"), Some(candidate)) = (parts.next(), parts.next()) else { continue };
        if candidate.parse::<Ipv4Addr>().is_err() || !seen.insert(candidate.to_owned()) {
            continue;
        }
        result.push(Nameserver::new(candidate));
    }
    result
}

/// The host's nameservers; none when they cannot be read.
#[cfg(not(windows))]
pub fn system_nameservers() -> Vec<Nameserver> {
    nameservers_from(Path::new(DEFAULT_RESOLV_CONF_PATH))
}

/// The host's nameservers; none when they cannot be read.
#[cfg(windows)]
pub fn system_nameservers() -> Vec<Nameserver> {
    match trail_windows::nameservers() {
        Ok(servers) => servers.into_iter().map(|address| Nameserver::new(address.to_string())).collect(),
        Err(error) => {
            LOG.debug("Could not read the nameservers for direct DNS", &[("error", LogValue::error(&error))]);
            Vec::new()
        }
    }
}

pub fn nameservers_from(path: &Path) -> Vec<Nameserver> {
    match std::fs::read_to_string(path) {
        Ok(text) => parse_resolv_conf(&text),
        Err(error) => {
            LOG.debug("Could not read resolv.conf for direct DNS", &[("error", LogValue::error(&error))]);
            Vec::new()
        }
    }
}

fn unbracketed(host: &str) -> &str {
    host.strip_prefix('[').and_then(|inner| inner.strip_suffix(']')).unwrap_or(host)
}

pub fn is_ip_literal(host: &str) -> bool {
    unbracketed(host).parse::<IpAddr>().is_ok()
}

/// True for IP literals and local-only host names that should stay on the system resolver.
pub fn is_local_or_literal(host: &str) -> bool {
    if is_ip_literal(host) {
        return true;
    }
    let lowered = host.to_lowercase();
    let normalized = lowered.trim_end_matches('.');
    normalized == "localhost" || normalized.ends_with(".localhost") || normalized.ends_with(".local")
}

/// Host-local, private or VPN (RFC 1918, CGNAT `100.64.0.0/10`, IPv6 unique local), or public.
pub fn classify(address: &str) -> AddressClassification {
    match unbracketed(address).parse::<IpAddr>() {
        Ok(IpAddr::V4(address)) => classify_v4(address),
        Ok(IpAddr::V6(address)) => classify_v6(address),
        Err(_) => AddressClassification::Public,
    }
}

fn classify_v4(address: Ipv4Addr) -> AddressClassification {
    let [a, b, _, _] = address.octets();
    if a == 127 || a == 0 || (a == 169 && b == 254) {
        return AddressClassification::Local;
    }
    if a == 10
        || (a == 172 && (16..=31).contains(&b))
        || (a == 192 && b == 168)
        || (a == 100 && (64..=127).contains(&b))
    {
        return AddressClassification::Private;
    }
    AddressClassification::Public
}

fn classify_v6(address: Ipv6Addr) -> AddressClassification {
    if let Some(mapped) = address.to_ipv4_mapped() {
        return classify_v4(mapped);
    }
    let bytes = address.octets();
    if address.is_unspecified() || address.is_loopback() || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) {
        return AddressClassification::Local;
    }
    if bytes[0] & 0xFE == 0xFC {
        return AddressClassification::Private;
    }
    AddressClassification::Public
}

pub fn is_public_only<S: AsRef<str>>(addresses: &[S]) -> bool {
    !addresses.is_empty() && addresses.iter().all(|address| classify(address.as_ref()) == AddressClassification::Public)
}

/// A standard RFC 1035 recursive A/IN query.
pub fn encode_a_query(host: &str, transaction_id: u16) -> Option<Vec<u8>> {
    let lowered = host.to_lowercase();
    let trimmed = lowered.trim_end_matches('.');
    if trimmed.is_empty() {
        return None;
    }
    let mut name = Vec::new();
    for label in trimmed.split('.') {
        let length = u8::try_from(label.len()).ok().filter(|length| (1..=63).contains(length))?;
        name.push(length);
        name.extend_from_slice(label.as_bytes());
    }
    name.push(0);
    if name.len() > 255 {
        return None;
    }
    let mut packet = Vec::with_capacity(12 + name.len() + 4);
    packet.extend_from_slice(&transaction_id.to_be_bytes());
    // Recursion desired, one question, no records.
    packet.extend_from_slice(&[0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    packet.extend_from_slice(&name);
    // QTYPE A, QCLASS IN.
    packet.extend_from_slice(&[0x00, 0x01, 0x00, 0x01]);
    Some(packet)
}

/// A domain name with compression pointers, bounded in length, jumps and against cycles; with
/// the offset after it.
pub fn decode_name(packet: &[u8], start: usize) -> Result<(String, usize), DnsDecodeError> {
    let mut offset = start;
    let mut next_offset = start;
    let mut jumped = false;
    let mut jumps = 0;
    let mut visited = HashSet::new();
    let mut labels: Vec<&str> = Vec::new();
    let mut total_wire_length = 1;
    loop {
        let &length_byte = packet.get(offset).ok_or(DnsDecodeError::Truncated)?;
        if length_byte == 0 {
            if !jumped {
                next_offset = offset + 1;
            }
            return Ok((labels.join(".").to_lowercase(), next_offset));
        }
        match length_byte & 0xC0 {
            0xC0 => {
                let &low = packet.get(offset + 1).ok_or(DnsDecodeError::Truncated)?;
                let pointer = usize::from(length_byte & 0x3F) << 8 | usize::from(low);
                if pointer >= packet.len() {
                    return Err(DnsDecodeError::InvalidPointer);
                }
                visited.insert(offset);
                if visited.contains(&pointer) {
                    return Err(DnsDecodeError::PointerLoop);
                }
                jumps += 1;
                if jumps > 16 {
                    return Err(DnsDecodeError::PointerLoop);
                }
                if !jumped {
                    next_offset = offset + 2;
                    jumped = true;
                }
                offset = pointer;
            }
            0x00 => {
                if !visited.insert(offset) {
                    return Err(DnsDecodeError::PointerLoop);
                }
                let length = usize::from(length_byte);
                let label = packet.get(offset + 1..offset + 1 + length).ok_or(DnsDecodeError::Truncated)?;
                total_wire_length += 1 + length;
                if total_wire_length > 255 {
                    return Err(DnsDecodeError::InvalidLabel);
                }
                labels.push(std::str::from_utf8(label).map_err(|_| DnsDecodeError::InvalidLabel)?);
                offset += 1 + length;
            }
            _ => return Err(DnsDecodeError::InvalidLabel),
        }
    }
}

fn word(packet: &[u8], offset: usize) -> Result<u16, DnsDecodeError> {
    match packet.get(offset..offset + 2) {
        Some(&[high, low]) => Ok(u16::from_be_bytes([high, low])),
        _ => Err(DnsDecodeError::Truncated),
    }
}

/// The IPv4 addresses of a response to `expected_transaction_id`, in order, following the CNAME
/// chain of the queried name.
pub fn decode_a_response(
    packet: &[u8],
    expected_transaction_id: u16,
    queried_host: Option<&str>,
) -> Result<Vec<String>, DnsDecodeError> {
    if packet.len() < 12 {
        return Err(DnsDecodeError::Truncated);
    }
    if word(packet, 0)? != expected_transaction_id {
        return Err(DnsDecodeError::MismatchedTransactionId);
    }
    let flags = word(packet, 2)?;
    if flags & 0x8000 == 0 {
        return Err(DnsDecodeError::NotAResponse);
    }
    let rcode = (flags & 0x000F) as u8;
    if rcode != 0 {
        return Err(DnsDecodeError::ErrorResponse { rcode });
    }
    if flags & 0x0200 != 0 {
        return Err(DnsDecodeError::TruncatedMessage);
    }
    let question_count = word(packet, 4)?;
    let answer_count = word(packet, 6)?;

    let mut offset = 12;
    let mut first_question = None;
    for _ in 0..question_count {
        let (name, next) = decode_name(packet, offset)?;
        if next + 4 > packet.len() {
            return Err(DnsDecodeError::Truncated);
        }
        first_question.get_or_insert(name);
        offset = next + 4;
    }

    let mut aliases: HashMap<String, String> = HashMap::new();
    let mut addresses_by_owner: HashMap<String, Vec<String>> = HashMap::new();
    let mut all_addresses = Vec::new();
    for _ in 0..answer_count {
        let (owner, next) = decode_name(packet, offset)?;
        if next + 10 > packet.len() {
            return Err(DnsDecodeError::Truncated);
        }
        let record_type = word(packet, next)?;
        let record_class = word(packet, next + 2)?;
        let data_length = usize::from(word(packet, next + 8)?);
        let data_start = next + 10;
        let data = packet.get(data_start..data_start + data_length).ok_or(DnsDecodeError::Truncated)?;
        if record_class == 1 && record_type == 5 {
            let (target, end) = decode_name(packet, data_start)?;
            if end != data_start + data_length {
                return Err(DnsDecodeError::InvalidLabel);
            }
            aliases.entry(owner).or_insert(target);
        } else if record_class == 1 && record_type == 1 {
            let &[a, b, c, d] = data else { return Err(DnsDecodeError::Truncated) };
            let address = Ipv4Addr::new(a, b, c, d).to_string();
            addresses_by_owner.entry(owner).or_default().push(address.clone());
            all_addresses.push(address);
        }
        offset = data_start + data_length;
    }

    let start = queried_host
        .map(str::to_owned)
        .or(first_question)
        .map(|name| name.to_lowercase().trim_end_matches('.').to_owned());
    let Some(mut current) = start.filter(|name| !name.is_empty()) else {
        return Ok(unique_preserving_order(all_addresses));
    };
    let mut seen_names = HashSet::from([current.clone()]);
    let mut resolved = Vec::new();
    for _ in 0..16 {
        if let Some(addresses) = addresses_by_owner.get(&current) {
            resolved.extend(addresses.iter().cloned());
        }
        match aliases.get(&current) {
            Some(next) if seen_names.insert(next.clone()) => current = next.clone(),
            _ => break,
        }
    }
    Ok(unique_preserving_order(resolved))
}

fn unique_preserving_order(items: Vec<String>) -> Vec<String> {
    let mut seen = HashSet::new();
    items.into_iter().filter(|item| seen.insert(item.clone())).collect()
}

#[derive(Debug)]
enum QueryError {
    InvalidServer,
    TimedOut,
    Socket(std::io::Error),
    Decode(DnsDecodeError),
}

impl fmt::Display for QueryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidServer => f.write_str("the nameserver is not an IP address"),
            Self::TimedOut => f.write_str("the query timed out"),
            Self::Socket(error) => error.fmt(f),
            Self::Decode(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for QueryError {}

/// Queries the nameservers in order over UDP until one returns at least one A record.
pub async fn resolve_direct_a(host: &str, nameservers: &[Nameserver], timeout: Duration) -> Vec<String> {
    if nameservers.is_empty() {
        return Vec::new();
    }
    let mut random = [0u8; 2];
    if let Err(error) = getrandom::fill(&mut random) {
        LOG.debug("Direct DNS has no transaction identifier", &[("error", LogValue::error(&error))]);
        return Vec::new();
    }
    let transaction_id = u16::from_be_bytes(random);
    let Some(query) = encode_a_query(host, transaction_id) else { return Vec::new() };
    for server in nameservers {
        let answered = tokio::time::timeout(timeout, query_server(host, &query, transaction_id, server)).await;
        match answered.unwrap_or(Err(QueryError::TimedOut)) {
            Ok(addresses) if !addresses.is_empty() => return addresses,
            Ok(_) => {}
            Err(error) => LOG.debug(
                "Direct UDP DNS query failed",
                &[
                    ("host", LogValue::private(host)),
                    ("nameserver", LogValue::private(&server.host)),
                    ("error", LogValue::error(&error)),
                ],
            ),
        }
    }
    Vec::new()
}

async fn query_server(
    host: &str,
    query: &[u8],
    transaction_id: u16,
    server: &Nameserver,
) -> Result<Vec<String>, QueryError> {
    let address: IpAddr = server.host.parse().map_err(|_| QueryError::InvalidServer)?;
    let server = SocketAddr::new(address, server.port);
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).await.map_err(QueryError::Socket)?;
    socket.send_to(query, server).await.map_err(QueryError::Socket)?;
    let mut packet = vec![0u8; 65_535];
    loop {
        let (length, sender) = socket.recv_from(&mut packet).await.map_err(QueryError::Socket)?;
        if sender != server {
            continue;
        }
        match decode_a_response(&packet[..length], transaction_id, Some(host)) {
            // A stray packet of another transaction: the real reply may still come.
            Err(DnsDecodeError::MismatchedTransactionId) => {}
            result => return result.map_err(QueryError::Decode),
        }
    }
}
