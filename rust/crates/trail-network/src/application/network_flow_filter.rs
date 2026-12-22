//! Narrows a traffic's retained flows before the recency limit is applied.
//!
//! Telemetry can fill the bounded ring with identical POSTs and push the one API call a person
//! asked about out of the last flows; filtering the whole ring in the daemon is what lets the
//! query find it. All given criteria must match.

use std::ops::RangeInclusive;

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::support::url_components::UrlComponents;
use crate::tools::network_event_models::{NetworkEvent, NetworkEventKind};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct NetworkFlowFilter {
    /// A case-insensitive substring of the URL's host.
    pub host: Option<String>,
    /// The HTTP method, ignoring case.
    pub method: Option<String>,
    /// An exact status or a class; a flow without a response never matches.
    pub status_range: Option<RangeInclusive<i64>>,
    /// A case-sensitive substring of the URL's path.
    pub route: Option<String>,
}

impl NetworkFlowFilter {
    pub fn new(
        host: Option<String>,
        method: Option<String>,
        status: Option<&str>,
        route: Option<String>,
    ) -> TrailResult<Self> {
        let non_empty = |value: Option<String>, field: &str| match value {
            Some(value) if value.is_empty() => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("The Network {field} filter must not be empty."),
            )
            .detail("field", field)),
            value => Ok(value),
        };
        Ok(Self {
            host: non_empty(host, "host")?,
            method: non_empty(method, "method")?,
            route: non_empty(route, "route")?,
            status_range: status.map(Self::parse_status).transpose()?,
        })
    }

    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }

    /// `404` is that code alone, `4xx` the whole class.
    pub fn parse_status(value: &str) -> TrailResult<RangeInclusive<i64>> {
        let characters: Vec<char> = value.to_lowercase().chars().collect();
        if let [class, second, third] = characters[..]
            && let Some(digit) = class.to_digit(10).filter(|digit| (1..=5).contains(digit))
        {
            let base = i64::from(digit) * 100;
            if second == 'x' && third == 'x' {
                return Ok(base..=base + 99);
            }
            if let Ok(code) = value.parse::<i64>()
                && (100..=599).contains(&code)
            {
                return Ok(code..=code);
            }
        }
        Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The Network status filter must be a code such as 404 or a class such as 4xx.",
        )
        .detail("field", "status"))
    }

    /// Whether one flow, judged by all its events, satisfies every given criterion.
    pub fn matches(&self, events: &[&NetworkEvent]) -> bool {
        let request = events.iter().find(|event| event.kind == NetworkEventKind::Request);
        let response = events.iter().rev().find(|event| event.kind == NetworkEventKind::Response);
        if let Some(method) = &self.method {
            let observed = request.and_then(|request| request.method.as_deref());
            if !observed.is_some_and(|observed| observed.eq_ignore_ascii_case(method)) {
                return false;
            }
        }
        if let Some(range) = &self.status_range
            && !response.and_then(|response| response.status).is_some_and(|status| range.contains(&status))
        {
            return false;
        }
        if self.host.is_some() || self.route.is_some() {
            let Some(components) = request.and_then(|request| request.url.as_deref()).and_then(UrlComponents::parse)
            else {
                return false;
            };
            if let Some(host) = &self.host {
                let wanted = host.to_lowercase();
                if !components.host.as_ref().is_some_and(|observed| observed.to_lowercase().contains(&wanted)) {
                    return false;
                }
            }
            if let Some(route) = &self.route
                && !components.path().contains(route.as_str())
            {
                return false;
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::network_event_models::NetworkHeaders;

    const AT: &str = "2026-11-08T12:00:00Z";

    fn request(method: &str, url: &str) -> NetworkEvent {
        NetworkEvent::request("flow", AT, None, method, url, NetworkHeaders::new(), None).unwrap()
    }

    fn response(status: i64) -> NetworkEvent {
        NetworkEvent::response("flow", AT, None, status, None, NetworkHeaders::new(), None).unwrap()
    }

    fn filter(
        host: Option<&str>,
        method: Option<&str>,
        status: Option<&str>,
        route: Option<&str>,
    ) -> NetworkFlowFilter {
        let owned = |value: Option<&str>| value.map(str::to_owned);
        NetworkFlowFilter::new(owned(host), owned(method), status, owned(route)).unwrap()
    }

    #[test]
    fn status_parses_codes_and_classes_and_rejects_anything_else() {
        assert_eq!(NetworkFlowFilter::parse_status("404").unwrap(), 404..=404);
        assert_eq!(NetworkFlowFilter::parse_status("4xx").unwrap(), 400..=499);
        assert_eq!(NetworkFlowFilter::parse_status("5XX").unwrap(), 500..=599);
        for bad in ["", "40", "6xx", "4x4", "99", "abc", "4040"] {
            assert!(NetworkFlowFilter::parse_status(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn an_empty_criterion_is_rejected_and_an_absent_one_is_not() {
        assert!(NetworkFlowFilter::new(Some(String::new()), None, None, None).is_err());
        assert!(NetworkFlowFilter::new(None, None, None, None).unwrap().is_empty());
    }

    #[test]
    fn host_is_a_case_insensitive_substring_method_exact_route_case_sensitive_all_anded() {
        let (first, second) = (request("POST", "https://Api.Example.com/v2/orders?x=1"), response(503));
        let flow = [&first, &second];
        assert!(filter(Some("example.com"), None, None, None).matches(&flow));
        assert!(!filter(Some("fullstory"), None, None, None).matches(&flow));
        assert!(filter(None, Some("post"), None, None).matches(&flow));
        assert!(!filter(None, Some("PO"), None, None).matches(&flow));
        assert!(filter(None, None, Some("5xx"), None).matches(&flow));
        assert!(filter(None, None, Some("503"), None).matches(&flow));
        assert!(!filter(None, None, Some("4xx"), None).matches(&flow));
        assert!(filter(None, None, None, Some("/v2/ord")).matches(&flow));
        assert!(!filter(None, None, None, Some("/V2")).matches(&flow));
        assert!(filter(Some("example"), Some("POST"), Some("5xx"), Some("orders")).matches(&flow));
        assert!(!filter(Some("example"), Some("GET"), None, None).matches(&flow));
    }

    #[test]
    fn a_flow_without_a_response_never_matches_a_status_filter() {
        let only = request("GET", "https://a.test/");
        assert!(!filter(None, None, Some("2xx"), None).matches(&[&only]));
        assert!(filter(None, Some("GET"), None, None).matches(&[&only]));
    }
}
