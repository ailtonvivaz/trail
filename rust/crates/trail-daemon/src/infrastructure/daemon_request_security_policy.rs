//! Which local requests the daemon answers: sent to its exact loopback host, from no web page, with
//! its bearer token.

use super::DaemonBearerToken;

/// Why a request was refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonRequestRejection {
    ForbiddenHost,
    ForbiddenOrigin,
    Unauthenticated,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DaemonRequestSecurityPolicy {
    pub expected_host: String,
    pub bearer_token: DaemonBearerToken,
}

impl DaemonRequestSecurityPolicy {
    pub fn new(expected_host: impl Into<String>, bearer_token: DaemonBearerToken) -> Self {
        Self { expected_host: expected_host.into(), bearer_token }
    }

    pub fn validate(
        &self,
        host: Option<&str>,
        origin: Option<&str>,
        authorization: Option<&str>,
    ) -> Result<(), DaemonRequestRejection> {
        if host != Some(self.expected_host.as_str()) {
            return Err(DaemonRequestRejection::ForbiddenHost);
        }
        if origin.is_some() {
            return Err(DaemonRequestRejection::ForbiddenOrigin);
        }
        let Some(candidate) = authorization.and_then(|value| value.strip_prefix("Bearer ")) else {
            return Err(DaemonRequestRejection::Unauthenticated);
        };
        if !self.bearer_token.matches(candidate) {
            return Err(DaemonRequestRejection::Unauthenticated);
        }
        Ok(())
    }
}
