//! A W3C WebDriver client: one reused connection, the access key only in the header, and no
//! redirect that leaves the server.

use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use reqwest::header::{AUTHORIZATION, HeaderValue};
use reqwest::redirect::Policy;
use reqwest::{Method, Url};
use serde_json::Value;

use crate::failure::WebDriverFailure;
use crate::registry::Secret;

const MAXIMUM_MESSAGE_CHARACTERS: usize = 300;

pub(crate) struct WebDriverClient {
    http: reqwest::Client,
    base: String,
    authorization: Option<HeaderValue>,
    /// Never to show in a message, whatever the server echoes back.
    secrets: Vec<String>,
    /// The server runs here, so its physical devices are the ones plugged into this computer.
    pub(crate) on_this_computer: bool,
}

impl WebDriverClient {
    pub(crate) fn new(url: &Url, credentials: Option<(&str, &Secret)>, private: Vec<String>) -> Option<Self> {
        let mut secrets = private;
        let authorization = credentials.map(|(username, key)| {
            let token = STANDARD.encode(format!("{username}:{}", key.expose()));
            secrets.push(key.expose().to_owned());
            secrets.push(token.clone());
            format!("Basic {token}")
        });
        let authorization = match authorization {
            Some(value) => {
                let mut value = HeaderValue::from_str(&value).ok()?;
                value.set_sensitive(true);
                Some(value)
            }
            None => None,
        };
        let redirects = Policy::custom(|attempt| {
            let next = attempt.url();
            let same = attempt.previous().first().is_some_and(|first| {
                first.host_str() == next.host_str()
                    && first.port_or_known_default() == next.port_or_known_default()
                    && first.scheme() == next.scheme()
            });
            if same && attempt.previous().len() < 5 { attempt.follow() } else { attempt.stop() }
        });
        let mut builder = reqwest::Client::builder().redirect(redirects).connect_timeout(Duration::from_secs(15));
        if crate::registry::is_local_address(url) {
            builder = builder.no_proxy();
        }
        // A server echoes what it was sent as JSON, where a quote or a backslash is written escaped.
        let escaped: Vec<String> = secrets
            .iter()
            .filter_map(|secret| serde_json::to_string(secret).ok())
            .filter_map(|quoted| quoted.strip_prefix('"')?.strip_suffix('"').map(str::to_owned))
            .collect();
        secrets.extend(escaped);
        secrets.retain(|secret| !secret.is_empty());
        // The longest first: one secret inside another must not leave the rest of it showing.
        secrets.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));
        secrets.dedup();
        Some(Self {
            http: builder.build().ok()?,
            base: url.as_str().trim_end_matches('/').to_owned(),
            authorization,
            secrets,
            on_this_computer: crate::registry::is_this_computer(url),
        })
    }

    /// The `value` of the answer to `method` on `path`, relative to the server's address.
    pub(crate) async fn request(
        &self,
        method: Method,
        path: &str,
        body: Option<&Value>,
        timeout: Duration,
    ) -> Result<Value, WebDriverFailure> {
        let mut request = self.http.request(method.clone(), format!("{}/{path}", self.base)).timeout(timeout);
        if let Some(authorization) = &self.authorization {
            request = request.header(AUTHORIZATION, authorization.clone());
        }
        if method == Method::POST {
            let empty = Value::Object(serde_json::Map::new());
            let body = serde_json::to_vec(body.unwrap_or(&empty)).unwrap_or_default();
            request = request.header("Content-Type", "application/json; charset=utf-8").body(body);
        }
        let response = request.send().await.map_err(|error| failure_of(&error))?;
        let status = response.status();
        let bytes = response.bytes().await.map_err(|error| failure_of(&error))?;
        let mut answer: Value = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        let value = answer.get_mut("value").map(Value::take).unwrap_or(Value::Null);
        if status.is_success() {
            return Ok(value);
        }
        if status.is_redirection() {
            return Err(WebDriverFailure::refused(
                status.as_u16(),
                "redirect",
                "The server redirected to another address, which Trail does not follow.",
            ));
        }
        let text = |key: &str| value.get(key).and_then(Value::as_str);
        // A gateway in front of the server answers this way after passing the request on.
        if status.is_server_error() && text("error").is_none() {
            return Err(WebDriverFailure::NoAnswer { timed_out: status.as_u16() == 504 });
        }
        let error = text("error").unwrap_or("http error").to_owned();
        let message = text("message").map_or_else(|| format!("HTTP {}", status.as_u16()), |text| self.redacted(text));
        Err(WebDriverFailure::refused(status.as_u16(), error, message))
    }

    /// The first line of a server's text, bounded and without anything private.
    fn redacted(&self, text: &str) -> String {
        let mut text = text.to_owned();
        for secret in &self.secrets {
            text = text.replace(secret.as_str(), "…");
        }
        text.lines().next().unwrap_or_default().chars().take(MAXIMUM_MESSAGE_CHARACTERS).collect()
    }
}

fn failure_of(error: &reqwest::Error) -> WebDriverFailure {
    if error.is_connect() || error.is_builder() {
        WebDriverFailure::Unreachable
    } else {
        WebDriverFailure::NoAnswer { timed_out: error.is_timeout() }
    }
}
