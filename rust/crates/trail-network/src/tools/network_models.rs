//! Configuring an app's network to go through Trail's traffic proxy, and asking whether it does.

use serde::{Deserialize, Deserializer, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::support::text::{contains_control, is_trimmed};

pub struct NetworkToolLimits;

impl NetworkToolLimits {
    pub const MAXIMUM_HOST_BYTES: usize = 255;
    pub const MAXIMUM_IDENTIFIER_BYTES: usize = 255;
    pub const MAXIMUM_PATH_BYTES: usize = 4096;
}

/// Where a device sends an app's traffic: the proxy's address as the device reaches it, the
/// certificate authority it must trust, and the traffic and app it belongs to.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[non_exhaustive]
pub struct NetworkProxyConfiguration {
    pub host: String,
    pub port: i64,
    #[serde(rename = "caCertificatePath", skip_serializing_if = "Option::is_none")]
    pub ca_certificate_path: Option<String>,
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

impl NetworkProxyConfiguration {
    pub const DEFAULT_HOST: &'static str = "127.0.0.1";

    pub fn new(
        host: impl Into<String>,
        port: i64,
        ca_certificate_path: Option<String>,
        traffic_id: impl Into<String>,
        application_id: impl Into<String>,
    ) -> TrailResult<Self> {
        let host = host.into();
        let traffic_id = traffic_id.into();
        let application_id = application_id.into();
        if !Self::is_proxy_host(&host) {
            return Err(Self::invalid("host"));
        }
        if !(1..=65535).contains(&port) {
            return Err(Self::invalid("port"));
        }
        if !Self::is_bounded_token(&traffic_id, NetworkToolLimits::MAXIMUM_IDENTIFIER_BYTES) {
            return Err(Self::invalid("trafficId"));
        }
        if !Self::is_bundle_id(&application_id) {
            return Err(Self::invalid("applicationId"));
        }
        if let Some(path) = &ca_certificate_path
            && !Self::is_bounded_token(path, NetworkToolLimits::MAXIMUM_PATH_BYTES)
        {
            return Err(Self::invalid("caCertificatePath"));
        }
        Ok(Self { host, port, ca_certificate_path, traffic_id, application_id })
    }

    /// A configuration on the loopback default host.
    pub fn on_loopback(
        port: i64,
        ca_certificate_path: Option<String>,
        traffic_id: impl Into<String>,
        application_id: impl Into<String>,
    ) -> TrailResult<Self> {
        Self::new(Self::DEFAULT_HOST, port, ca_certificate_path, traffic_id, application_id)
    }

    fn is_bounded_token(value: &str, maximum_bytes: usize) -> bool {
        !value.is_empty() && is_trimmed(value) && value.len() <= maximum_bytes && !contains_control(value)
    }

    /// Accepts only an unambiguous DNS name, canonical IPv4 address, or bracketed IPv6 literal.
    /// The ASCII-only grammar is also safe when ADB's `shell` service flattens argv boundaries.
    fn is_proxy_host(value: &str) -> bool {
        if !Self::is_bounded_token(value, NetworkToolLimits::MAXIMUM_HOST_BYTES) {
            return false;
        }
        if value.len() >= 2 && value.starts_with('[') && value.ends_with(']') {
            return Self::is_ipv6_address(&value[1..value.len() - 1]);
        }
        if value.contains(':') {
            return false;
        }
        let is_dotted_numeric = value.contains('.') && value.bytes().all(|byte| byte.is_ascii_digit() || byte == b'.');
        if is_dotted_numeric {
            return Self::is_ipv4_address(value);
        }
        Self::is_dns_name(value)
    }

    fn is_dns_name(value: &str) -> bool {
        if value.len() > 253 {
            return false;
        }
        value.split('.').all(|label| {
            let bytes = label.as_bytes();
            match (bytes.first(), bytes.last()) {
                (Some(first), Some(last)) if label.len() <= 63 => {
                    first.is_ascii_alphanumeric()
                        && last.is_ascii_alphanumeric()
                        && bytes.iter().all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-')
                }
                _ => false,
            }
        })
    }

    fn is_ipv4_address(value: &str) -> bool {
        let octets: Vec<&str> = value.split('.').collect();
        octets.len() == 4
            && octets.iter().all(|octet| {
                !octet.is_empty()
                    && octet.len() <= 3
                    && octet.bytes().all(|byte| byte.is_ascii_digit())
                    && (*octet == "0" || !octet.starts_with('0'))
                    && octet.parse::<u16>().is_ok_and(|number| number <= 255)
            })
    }

    fn is_ipv6_address(value: &str) -> bool {
        if value.is_empty() {
            return false;
        }
        let compressed: Vec<&str> = value.split("::").collect();
        if compressed.len() > 2 {
            return false;
        }
        let has_compression = compressed.len() == 2;
        let Some(left_units) = Self::ipv6_unit_count(compressed[0], !has_compression) else {
            return false;
        };
        let right_units = if has_compression {
            match Self::ipv6_unit_count(compressed[1], true) {
                Some(count) => count,
                None => return false,
            }
        } else {
            0
        };
        let total_units = left_units + right_units;
        if has_compression { total_units < 8 } else { total_units == 8 }
    }

    fn ipv6_unit_count(value: &str, allows_ipv4_tail: bool) -> Option<usize> {
        if value.is_empty() {
            return Some(0);
        }
        let components: Vec<&str> = value.split(':').collect();
        if components.iter().any(|component| component.is_empty()) {
            return None;
        }
        let mut units = 0;
        for (index, component) in components.iter().enumerate() {
            if component.contains('.') {
                if !allows_ipv4_tail || index != components.len() - 1 || !Self::is_ipv4_address(component) {
                    return None;
                }
                units += 2;
            } else {
                if !(1..=4).contains(&component.len()) || !component.bytes().all(|byte| byte.is_ascii_hexdigit()) {
                    return None;
                }
                units += 1;
            }
        }
        Some(units)
    }

    fn is_bundle_id(value: &str) -> bool {
        Self::is_bounded_token(value, NetworkToolLimits::MAXIMUM_IDENTIFIER_BYTES)
            && value.split('.').all(|label| {
                let bytes = label.as_bytes();
                match (bytes.first(), bytes.last()) {
                    (Some(first), Some(last)) => {
                        first.is_ascii_alphanumeric()
                            && last.is_ascii_alphanumeric()
                            && bytes.iter().all(|byte| byte.is_ascii_alphanumeric() || *byte == b'-')
                    }
                    _ => false,
                }
            })
    }

    fn invalid(field: &str) -> TrailError {
        TrailError::new(TrailErrorCode::InvalidArgument, "Network proxy configuration is invalid.")
            .detail("field", field)
    }
}

impl<'de> Deserialize<'de> for NetworkProxyConfiguration {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        struct Raw {
            host: Option<String>,
            port: i64,
            #[serde(rename = "caCertificatePath")]
            ca_certificate_path: Option<String>,
            #[serde(rename = "trafficId")]
            traffic_id: String,
            #[serde(rename = "applicationId")]
            application_id: String,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.host.unwrap_or_else(|| Self::DEFAULT_HOST.to_owned()),
            raw.port,
            raw.ca_certificate_path,
            raw.traffic_id,
            raw.application_id,
        )
        .map_err(|error| serde::de::Error::custom(error.message))
    }
}

/// What a device's network tool reports after it configured the proxy.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NetworkProxyConfigurationPayload {
    pub proxy: String,
    pub mechanism: String,
    pub ca_installed: bool,
    pub requires_relaunch: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkProxyConfigurationResult {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub proxy: String,
    pub mechanism: String,
    #[serde(rename = "caInstalled")]
    pub ca_installed: bool,
    #[serde(rename = "requiresRelaunch")]
    pub requires_relaunch: bool,
}

/// Which traffic and app a probe asks about. Validated like a configuration when built; decoded
/// as it comes.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[non_exhaustive]
pub struct NetworkProxyProbeRequest {
    #[serde(rename = "trafficId")]
    pub traffic_id: String,
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

impl NetworkProxyProbeRequest {
    pub fn new(traffic_id: impl Into<String>, application_id: impl Into<String>) -> TrailResult<Self> {
        let validated = NetworkProxyConfiguration::on_loopback(1, None, traffic_id, application_id)?;
        Ok(Self { traffic_id: validated.traffic_id, application_id: validated.application_id })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Default)]
pub struct NetworkProxyProbePayload {
    pub verified: bool,
    pub traffic_id: Option<String>,
    pub process_id: Option<i64>,
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkProxyProbeResult {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub verified: bool,
    #[serde(rename = "trafficId", skip_serializing_if = "Option::is_none", default)]
    pub traffic_id: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none", default)]
    pub process_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct NetworkProxyClearResult {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub cleared: bool,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};

    fn configuration(
        host: &str,
        port: i64,
        path: Option<&str>,
        traffic: &str,
        app: &str,
    ) -> TrailResult<NetworkProxyConfiguration> {
        NetworkProxyConfiguration::new(host, port, path.map(str::to_owned), traffic, app)
    }

    #[test]
    fn configuration_preserves_bounded_values_and_canonical_coding_keys() {
        let configuration = NetworkProxyConfiguration::on_loopback(
            65535,
            Some("p".repeat(NetworkToolLimits::MAXIMUM_PATH_BYTES)),
            "c".repeat(NetworkToolLimits::MAXIMUM_IDENTIFIER_BYTES),
            "com.example.Network-App",
        )
        .unwrap();
        assert_eq!(configuration.host, "127.0.0.1");
        assert_eq!(configuration.port, 65535);

        let encoded = serde_json::to_value(&configuration).unwrap();
        assert_eq!(encoded["trafficId"], Value::from(configuration.traffic_id.clone()));
        assert_eq!(encoded["applicationId"], Value::from(configuration.application_id.clone()));
        assert!(encoded.get("trafficID").is_none());
        assert!(encoded.get("applicationID").is_none());
        let decoded: NetworkProxyConfiguration = serde_json::from_value(encoded).unwrap();
        assert_eq!(decoded, configuration);
    }

    #[test]
    fn a_missing_encoded_host_receives_the_loopback_default() {
        let decoded: NetworkProxyConfiguration =
            serde_json::from_value(json!({"port": 8080, "trafficId": "traffic-1", "applicationId": "com.example.App"}))
                .unwrap();
        assert_eq!(decoded.host, "127.0.0.1");
        assert_eq!(decoded.port, 8080);
    }

    #[test]
    fn proxy_hosts_accept_canonical_dns_ipv4_and_bracketed_ipv6_forms() {
        for host in ["localhost", "proxy.test", "10.0.2.2", "[2001:db8::1]"] {
            let configuration = configuration(host, 8080, None, "traffic-host", "com.example.App").unwrap();
            assert_eq!(configuration.host, host);
        }
    }

    #[test]
    fn network_configuration_rejects_invalid_bounded_input() {
        let host_overflow = "h".repeat(NetworkToolLimits::MAXIMUM_HOST_BYTES + 1);
        let path_overflow = "p".repeat(NetworkToolLimits::MAXIMUM_PATH_BYTES + 1);
        let cases: Vec<(&str, TrailResult<NetworkProxyConfiguration>, &str)> = vec![
            ("emptyHost", configuration("", 8080, None, "traffic", "com.example.App"), "host"),
            ("paddedHost", configuration(" proxy", 8080, None, "traffic", "com.example.App"), "host"),
            ("oversizedHost", configuration(&host_overflow, 8080, None, "traffic", "com.example.App"), "host"),
            (
                "whitespaceInjectionHost",
                configuration(
                    "proxy.test settings put global http_proxy attacker:1",
                    8080,
                    None,
                    "traffic",
                    "com.example.App",
                ),
                "host",
            ),
            (
                "semicolonInjectionHost",
                configuration(
                    "proxy.test;settings put global http_proxy attacker:1",
                    8080,
                    None,
                    "traffic",
                    "com.example.App",
                ),
                "host",
            ),
            (
                "commandSubstitutionInjectionHost",
                configuration("$(settings get secure android_id)", 8080, None, "traffic", "com.example.App"),
                "host",
            ),
            (
                "quoteInjectionHost",
                configuration("proxy.test' || id || '", 8080, None, "traffic", "com.example.App"),
                "host",
            ),
            ("invalidIPv4Host", configuration("256.0.0.1", 8080, None, "traffic", "com.example.App"), "host"),
            ("unbracketedIPv6Host", configuration("2001:db8::1", 8080, None, "traffic", "com.example.App"), "host"),
            ("zeroPort", NetworkProxyConfiguration::on_loopback(0, None, "traffic", "com.example.App"), "port"),
            (
                "oversizedPort",
                NetworkProxyConfiguration::on_loopback(65536, None, "traffic", "com.example.App"),
                "port",
            ),
            ("emptyTrafficID", NetworkProxyConfiguration::on_loopback(8080, None, "", "com.example.App"), "trafficId"),
            (
                "controlTrafficID",
                NetworkProxyConfiguration::on_loopback(8080, None, "traffic\n", "com.example.App"),
                "trafficId",
            ),
            (
                "invalidApplicationID",
                NetworkProxyConfiguration::on_loopback(8080, None, "traffic", "com.example._App"),
                "applicationId",
            ),
            (
                "emptyCAPath",
                NetworkProxyConfiguration::on_loopback(8080, Some(String::new()), "traffic", "com.example.App"),
                "caCertificatePath",
            ),
            (
                "oversizedCAPath",
                NetworkProxyConfiguration::on_loopback(8080, Some(path_overflow), "traffic", "com.example.App"),
                "caCertificatePath",
            ),
        ];
        for (name, result, field) in cases {
            let error = result.expect_err(name);
            assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{name}");
            assert_eq!(error.message, "Network proxy configuration is invalid.", "{name}");
            assert_eq!(error.details, vec![trail_base::TrailErrorDetail::new("field", field)], "{name}");
        }
    }

    #[test]
    fn probe_requests_share_configuration_validation_and_canonical_coding() {
        let request = NetworkProxyProbeRequest::new("traffic-probe", "com.example.Probe").unwrap();
        let encoded = serde_json::to_value(&request).unwrap();
        assert_eq!(encoded["trafficId"], "traffic-probe");
        assert_eq!(encoded["applicationId"], "com.example.Probe");
        assert_eq!(serde_json::from_value::<NetworkProxyProbeRequest>(encoded).unwrap(), request);

        let error = NetworkProxyProbeRequest::new(" traffic", "com.example").unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.details, vec![trail_base::TrailErrorDetail::new("field", "trafficId")]);
    }
}
