//! Whether a saved server answers, without opening a session.

use std::time::Duration;

use reqwest::{Method, Url};
use trail_base::TrailResult;

use crate::client::WebDriverClient;
use crate::failure::{Effect, WebDriverFailure, trail_error};
use crate::registry::AppiumRegistry;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AppiumCredentialsCheck {
    /// The server asks for them here and accepted them.
    Accepted,
    /// This address answers anyone: only opening a session proves the access key.
    ProvedOnlyByASession,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppiumServerCheck {
    pub credentials: AppiumCredentialsCheck,
}

impl AppiumRegistry {
    /// Reads the server's status, which costs nothing anywhere.
    pub async fn check_server(&self, name: &str) -> TrailResult<AppiumServerCheck> {
        let server = self.stored_server(name)?;
        let unusable = || trail_error(&WebDriverFailure::Unreachable, "server check", Effect::Read);
        let url = Url::parse(&server.url).map_err(|_| unusable())?;
        let status = |client: WebDriverClient| async move {
            client.request(Method::GET, "status", None, Duration::from_secs(20)).await
        };
        let signed = WebDriverClient::new(&url, server.credentials(), Vec::new()).ok_or_else(unusable)?;
        status(signed).await.map_err(|failure| trail_error(&failure, "server check", Effect::Read))?;
        let anonymous = WebDriverClient::new(&url, None, Vec::new()).ok_or_else(unusable)?;
        let refuses_strangers = server.credentials().is_some()
            && matches!(status(anonymous).await, Err(WebDriverFailure::Refused { status: 401 | 403, .. }));
        Ok(AppiumServerCheck {
            credentials: if refuses_strangers {
                AppiumCredentialsCheck::Accepted
            } else {
                AppiumCredentialsCheck::ProvedOnlyByASession
            },
        })
    }
}
