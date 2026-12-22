//! Pairing and Wi‑Fi connection through the adb server.

use std::fmt;
use std::time::Duration;

use async_trait::async_trait;

use super::client::AdbServerClient;
use super::device_list::mdns_serial_number;
use super::wire::AdbServerError;

/// A pairing password or code. The value never appears in a debug or display form, a log line or
/// an encoded payload: it can only be read through [`with_value`](Self::with_value), at the one
/// place that sends it.
#[derive(Clone)]
pub struct AdbPairingSecret(String);

impl AdbPairingSecret {
    /// A QR password (12 hex digits) or the 6-digit code of the phone's pairing screen. Only ASCII
    /// letters and digits, at most 64 of them, because the value travels inside the
    /// `host:pair:<secret>:<address>` service name where `:` separates the fields.
    pub fn new(value: &str) -> Option<Self> {
        (!value.is_empty() && value.len() <= 64 && value.bytes().all(|byte| byte.is_ascii_alphanumeric()))
            .then(|| Self(value.to_owned()))
    }

    pub fn with_value<T>(&self, body: impl FnOnce(&str) -> T) -> T {
        body(&self.0)
    }
}

impl fmt::Debug for AdbPairingSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

impl fmt::Display for AdbPairingSecret {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("<redacted>")
    }
}

/// Where a phone listens for adb over Wi‑Fi: a literal IPv4 address or an IPv6 address in
/// brackets, and a port. Validated before it goes into an adb service name, so a stray `:` or
/// space cannot change which service is asked for.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AdbHostAddress {
    /// The address without brackets.
    pub host: String,
    pub port: u16,
}

impl AdbHostAddress {
    pub fn new(host: &str, port: u16) -> Option<Self> {
        (port > 0 && (is_ipv4(host) || is_ipv6(host))).then(|| Self { host: host.to_owned(), port })
    }

    /// `192.0.2.7:41789` or `[fe80::1]:41789`; `None` for anything else.
    pub fn parse(text: &str) -> Option<Self> {
        if let Some(bracketed) = text.strip_prefix('[') {
            let (host, rest) = bracketed.split_once(']')?;
            let port = rest.strip_prefix(':')?.parse().ok()?;
            return is_ipv6(host).then(|| Self::new(host, port)).flatten();
        }
        let mut parts = text.split(':');
        let (host, port) = (parts.next()?, parts.next()?);
        if parts.next().is_some() {
            return None;
        }
        Self::new(host, port.parse().ok()?)
    }
}

/// The form adb takes after `connect:`, `disconnect:` and `pair:<secret>:`.
impl fmt::Display for AdbHostAddress {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.host.contains(':') {
            write!(f, "[{}]:{}", self.host, self.port)
        } else {
            write!(f, "{}:{}", self.host, self.port)
        }
    }
}

fn is_ipv4(text: &str) -> bool {
    let octets: Vec<&str> = text.split('.').collect();
    octets.len() == 4
        && octets.iter().all(|octet| {
            !octet.is_empty()
                && octet.len() <= 3
                && octet.bytes().all(|byte| byte.is_ascii_digit())
                && octet.parse::<u16>().is_ok_and(|value| value <= 255)
        })
}

fn is_ipv6(text: &str) -> bool {
    (2..=45).contains(&text.len())
        && text.matches(':').count() >= 2
        && text.chars().all(|c| c.is_ascii_hexdigit() || c == ':' || c == '.')
}

/// The first 200 characters of adb's own text.
fn bounded(reason: &str) -> String {
    reason.chars().take(200).collect()
}

/// The answer to `host:pair:`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AdbPairOutcome {
    /// `Successfully paired to <address> [guid=adb-<serial>-<suffix>]`.
    Paired { guid: Option<String>, serial_number: Option<String> },
    /// `Failed: …` (wrong or expired code, no such pairing service). The reason is adb's own text.
    Rejected { reason: String },
}

impl AdbPairOutcome {
    pub fn parse(text: &str) -> Self {
        let trimmed = text.trim();
        if !trimmed.starts_with("Successfully paired") {
            let reason = trimmed.strip_prefix("Failed:").map_or(trimmed, str::trim);
            return Self::Rejected { reason: bounded(reason) };
        }
        let guid = trimmed.split_once("[guid=").and_then(|(_, rest)| rest.split_once(']')).map(|(guid, _)| guid);
        Self::Paired { guid: guid.map(str::to_owned), serial_number: guid.and_then(mdns_serial_number) }
    }
}

/// The answer to `host:connect:`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AdbConnectOutcome {
    /// `connected to <address>` or `already connected to <address>`.
    Connected { already_connected: bool },
    /// `failed to connect to '<address>': <reason>` (or an authentication failure).
    Failed { reason: String },
}

impl AdbConnectOutcome {
    pub fn parse(text: &str) -> Self {
        let trimmed = text.trim();
        if trimmed.starts_with("already connected") {
            Self::Connected { already_connected: true }
        } else if trimmed.starts_with("connected to") {
            Self::Connected { already_connected: false }
        } else {
            Self::Failed { reason: bounded(trimmed) }
        }
    }

    /// macOS refused the connection for lack of Local Network permission (`EHOSTUNREACH`): the
    /// same host answers a ping from another process. Also the plain case of a phone off the
    /// network, so callers say "check Local Network", never "denied".
    pub fn is_no_route_to_host(&self) -> bool {
        let Self::Failed { reason } = self else { return false };
        let lowered = reason.to_lowercase();
        lowered.contains("no route to host") || lowered.contains("ehostunreach")
    }
}

/// The answer to `host:disconnect:`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AdbDisconnectOutcome {
    Disconnected,
    /// `error: no such device '<address>'`, or any other text that is not `disconnected …`.
    NotConnected {
        reason: String,
    },
}

impl AdbDisconnectOutcome {
    pub fn parse(text: &str) -> Self {
        let trimmed = text.trim();
        if trimmed.starts_with("disconnected") {
            Self::Disconnected
        } else {
            Self::NotConnected { reason: bounded(trimmed) }
        }
    }
}

/// One service the adb server's mDNS found: `<instance>\t<type>\t<address>` per line of
/// `host:mdns:services`.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AdbMdnsService {
    /// The instance name: `trail-1a2b3c4d` for a QR pairing, `adb-<serial>-<suffix>` for a phone.
    pub instance: String,
    pub service_type: String,
    pub address: AdbHostAddress,
}

impl AdbMdnsService {
    pub const PAIRING_TYPE: &'static str = "_adb-tls-pairing._tcp";
    pub const CONNECT_TYPE: &'static str = "_adb-tls-connect._tcp";

    pub fn is_pairing(&self) -> bool {
        self.service_type.starts_with(Self::PAIRING_TYPE)
    }

    pub fn is_connect(&self) -> bool {
        self.service_type.starts_with(Self::CONNECT_TYPE)
    }

    /// Lines that are not a three-field service row (the header, blanks) are skipped.
    pub fn parse(text: &str) -> Vec<Self> {
        text.split(['\n', '\r'])
            .filter_map(|line| {
                let mut fields = line.split('\t').map(str::trim);
                let (instance, service_type, address) = (fields.next()?, fields.next()?, fields.next()?);
                let address = AdbHostAddress::parse(address)?;
                (!instance.is_empty()).then(|| Self {
                    instance: instance.to_owned(),
                    service_type: service_type.to_owned(),
                    address,
                })
            })
            .collect()
    }

    /// Whether `host:mdns:check` answers that the server's mDNS runs
    /// (`mdns daemon version [Openscreen discovery 0.0.0]`).
    pub fn is_running(check_answer: &str) -> bool {
        check_answer.trim().to_lowercase().starts_with("mdns daemon version")
    }
}

/// What pairing and Wi‑Fi connection need from the adb server. [`AdbServerClient`] is the real
/// one; tests script it.
#[async_trait]
pub trait AdbPairingControlling: Send + Sync {
    async fn pair(&self, address: &AdbHostAddress, secret: &AdbPairingSecret)
    -> Result<AdbPairOutcome, AdbServerError>;
    async fn connect(&self, address: &AdbHostAddress) -> Result<AdbConnectOutcome, AdbServerError>;
    async fn disconnect(&self, address: &AdbHostAddress) -> Result<AdbDisconnectOutcome, AdbServerError> {
        self.disconnect_target(&address.to_string()).await
    }
    /// `host:disconnect:<target>` with a raw target: an `ip:port` or an mDNS service name.
    async fn disconnect_target(&self, target: &str) -> Result<AdbDisconnectOutcome, AdbServerError>;
    async fn is_mdns_running(&self) -> Result<bool, AdbServerError>;
    async fn mdns_services(&self) -> Result<Vec<AdbMdnsService>, AdbServerError>;
}

pub const PAIR_TIMEOUT: Duration = Duration::from_secs(30);
pub const CONNECT_ANSWER_TIMEOUT: Duration = Duration::from_secs(10);

#[async_trait]
impl AdbPairingControlling for AdbServerClient {
    /// `host:pair:<secret>:<address>`. Errors name the service `host:pair`, never the secret.
    async fn pair(
        &self,
        address: &AdbHostAddress,
        secret: &AdbPairingSecret,
    ) -> Result<AdbPairOutcome, AdbServerError> {
        let service = secret.with_value(|value| format!("host:pair:{value}:{address}"));
        let payload = self.host_query_redacted(&service, "host:pair", PAIR_TIMEOUT).await?;
        Ok(AdbPairOutcome::parse(&String::from_utf8_lossy(&payload)))
    }

    async fn connect(&self, address: &AdbHostAddress) -> Result<AdbConnectOutcome, AdbServerError> {
        let service = format!("host:connect:{address}");
        // Nothing in a connect request is secret: it names itself.
        let payload = self.host_query_redacted(&service, &service, CONNECT_ANSWER_TIMEOUT).await?;
        Ok(AdbConnectOutcome::parse(&String::from_utf8_lossy(&payload)))
    }

    async fn disconnect_target(&self, target: &str) -> Result<AdbDisconnectOutcome, AdbServerError> {
        let payload = self.host_query(&format!("host:disconnect:{target}")).await?;
        Ok(AdbDisconnectOutcome::parse(&String::from_utf8_lossy(&payload)))
    }

    async fn is_mdns_running(&self) -> Result<bool, AdbServerError> {
        let payload = self.host_query("host:mdns:check").await?;
        Ok(AdbMdnsService::is_running(&String::from_utf8_lossy(&payload)))
    }

    async fn mdns_services(&self) -> Result<Vec<AdbMdnsService>, AdbServerError> {
        let payload = self.host_query("host:mdns:services").await?;
        Ok(AdbMdnsService::parse(&String::from_utf8_lossy(&payload)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rejected(reason: &str) -> AdbPairOutcome {
        AdbPairOutcome::Rejected { reason: reason.to_owned() }
    }

    #[test]
    fn a_pair_answer_names_the_device_through_its_guid() {
        assert_eq!(
            AdbPairOutcome::parse("Successfully paired to 192.0.2.117:41789 [guid=adb-TESTSERIAL01-aBcDeF]\n"),
            AdbPairOutcome::Paired {
                guid: Some("adb-TESTSERIAL01-aBcDeF".into()),
                serial_number: Some("TESTSERIAL01".into()),
            }
        );
        assert_eq!(
            AdbPairOutcome::parse("Successfully paired to 10.0.0.2:40000"),
            AdbPairOutcome::Paired { guid: None, serial_number: None }
        );
    }

    #[test]
    fn only_the_last_dash_splits_the_suffix_of_a_serial() {
        assert_eq!(mdns_serial_number("adb-R5CT-1234-aB3dE").as_deref(), Some("R5CT-1234"));
        assert_eq!(
            mdns_serial_number("adb-TESTSERIAL01-aBcDeF._adb-tls-connect._tcp").as_deref(),
            Some("TESTSERIAL01")
        );
        assert_eq!(mdns_serial_number("trail-1a2b3c4d"), None);
        assert_eq!(mdns_serial_number("adb--x"), None);
    }

    #[test]
    fn failed_and_unexpected_answers_are_rejections_with_a_bounded_reason() {
        assert_eq!(
            AdbPairOutcome::parse("Failed: Wrong password or invalid/expired pairing code"),
            rejected("Wrong password or invalid/expired pairing code")
        );
        assert_eq!(AdbPairOutcome::parse("something odd"), rejected("something odd"));
        assert_eq!(AdbPairOutcome::parse(&format!("Failed: {}", "x".repeat(500))), rejected(&"x".repeat(200)));
    }

    #[test]
    fn connect_answers() {
        assert_eq!(
            AdbConnectOutcome::parse("connected to 10.0.0.2:5555\n"),
            AdbConnectOutcome::Connected { already_connected: false }
        );
        assert_eq!(
            AdbConnectOutcome::parse("already connected to 10.0.0.2:5555"),
            AdbConnectOutcome::Connected { already_connected: true }
        );
        let refused = AdbConnectOutcome::parse("failed to connect to '192.0.2.117:38899': No route to host");
        assert!(refused.is_no_route_to_host());
        let other = AdbConnectOutcome::parse("failed to connect to '10.0.0.2:1': Connection refused");
        assert_eq!(
            other,
            AdbConnectOutcome::Failed { reason: "failed to connect to '10.0.0.2:1': Connection refused".into() }
        );
        assert!(!other.is_no_route_to_host());
        assert!(!AdbConnectOutcome::Connected { already_connected: false }.is_no_route_to_host());
    }

    #[test]
    fn disconnect_answers() {
        assert_eq!(AdbDisconnectOutcome::parse("disconnected 10.0.0.2:5555"), AdbDisconnectOutcome::Disconnected);
        assert_eq!(
            AdbDisconnectOutcome::parse("error: no such device '10.0.0.2:5555'"),
            AdbDisconnectOutcome::NotConnected { reason: "error: no such device '10.0.0.2:5555'".into() }
        );
    }

    #[test]
    fn mdns_services_are_three_field_rows_with_the_type_kept() {
        let services = AdbMdnsService::parse(
            "List of discovered mdns services\n\
             trail-1a2b3c4d\t_adb-tls-pairing._tcp.\t192.0.2.117:41789\n\
             adb-TESTSERIAL01-aBcDeF\t_adb-tls-connect._tcp\t192.0.2.117:38899\n\
             broken row\n\
             name\t_adb-tls-connect._tcp\tnot-an-address\n",
        );
        assert_eq!(services.len(), 2);
        assert!(services[0].is_pairing() && !services[0].is_connect());
        assert_eq!(Some(&services[0].address), AdbHostAddress::parse("192.0.2.117:41789").as_ref());
        assert!(services[1].is_connect());
        assert_eq!(mdns_serial_number(&services[1].instance).as_deref(), Some("TESTSERIAL01"));
    }

    #[test]
    fn mdns_check() {
        assert!(AdbMdnsService::is_running("mdns daemon version [Openscreen discovery 0.0.0]\n"));
        assert!(!AdbMdnsService::is_running("ERROR: mdns discovery disabled"));
    }

    #[test]
    fn addresses_are_ipv4_and_port_or_bracketed_ipv6_and_port_and_nothing_else() {
        let text = |value: &str| AdbHostAddress::parse(value).map(|address| address.to_string());
        assert_eq!(text("192.0.2.7:41789").as_deref(), Some("192.0.2.7:41789"));
        assert_eq!(text("[fe80::1]:5555").as_deref(), Some("[fe80::1]:5555"));
        assert_eq!(AdbHostAddress::parse("[fe80::1]:5555").unwrap().host, "fe80::1");
        for bad in [
            "",
            "192.0.2.7",
            "192.0.2.7:0",
            "192.0.2.7:70000",
            "300.1.1.1:5555",
            "192.0.2:5555",
            "phone.local:5555",
            "192.0.2.7:5555:1",
            "[fe80::1]5555",
            "[fe80::1:5555",
            "192.0.2.7:55 55",
            "192.0.2.7:5555;rm",
            "[not ipv6]:5555",
            "[::1%en0]:5555",
        ] {
            assert_eq!(AdbHostAddress::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn a_secret_is_letters_and_digits_only_and_never_prints() {
        for bad in ["", "12:34", "a b", &"1".repeat(65)] {
            assert!(AdbPairingSecret::new(bad).is_none(), "{bad}");
        }
        let secret = AdbPairingSecret::new("347291a1b2c3").unwrap();
        assert_eq!(format!("{secret}"), "<redacted>");
        assert_eq!(format!("{secret:?}"), "<redacted>");
        assert_eq!(secret.with_value(str::to_owned), "347291a1b2c3");
    }

    #[test]
    fn renaming_an_errors_service_replaces_only_that_service() {
        let service = "host:pair:347291:10.0.0.2:40000";
        let failed = |name: &str| AdbServerError::Failed { service: name.into(), reason: "no".into() };
        assert_eq!(failed(service).naming(service, "host:pair"), failed("host:pair"));
        assert_eq!(
            AdbServerError::Closed { service: service.into() }.naming(service, "host:pair"),
            AdbServerError::Closed { service: "host:pair".into() }
        );
        assert_eq!(failed("other").naming(service, "host:pair"), failed("other"));
        assert_eq!(
            AdbServerError::ServerUnavailable { port: 5037 }.naming(service, "host:pair"),
            AdbServerError::ServerUnavailable { port: 5037 }
        );
    }
}
