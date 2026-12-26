//! Where Apple serves the installer that carries its USB service.

use std::time::Duration;

use async_trait::async_trait;
use reqwest::{Url, redirect};
use trail_setup_download::{PackageDownloadError, client};

/// Always the current iTunes for Windows: the only installer Apple serves outside its Store with the
/// service inside.
const LINK: &str = "https://www.apple.com/itunes/download/win64";
const TIMEOUT: Duration = Duration::from_secs(30);

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AppleInstaller {
    pub url: Url,
    pub size_bytes: i64,
}

#[async_trait]
pub trait AppleInstallerSource: Send + Sync {
    /// The installer Apple serves now.
    async fn current(&self) -> Result<AppleInstaller, PackageDownloadError>;
}

pub struct AppleWebsite;

#[async_trait]
impl AppleInstallerSource for AppleWebsite {
    async fn current(&self) -> Result<AppleInstaller, PackageDownloadError> {
        let failed = |error: reqwest::Error| PackageDownloadError::from_http(&error);
        let of_apple = redirect::Policy::custom(|attempt| {
            if is_apple(attempt.url()) && attempt.previous().len() < 5 { attempt.follow() } else { attempt.stop() }
        });
        let client = client(reqwest::Client::builder().timeout(TIMEOUT).redirect(of_apple))?;
        let response = client.head(LINK).send().await.map_err(failed)?;
        let status_code = response.status().as_u16();
        if status_code != 200 {
            return Err(PackageDownloadError::Server { status_code });
        }
        // A HEAD has no body, so the length is read from the header itself.
        let size_bytes = response
            .headers()
            .get(reqwest::header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok()?.parse().ok())
            .filter(|size| *size > 0)
            .ok_or_else(|| PackageDownloadError::Unknown { detail: "no length for the installer".to_owned() })?;
        Ok(AppleInstaller { url: response.url().clone(), size_bytes })
    }
}

/// Only Apple's own servers, over https.
pub(crate) fn is_apple(url: &Url) -> bool {
    let of_apple = |host: &str| host == "apple.com" || host.ends_with(".apple.com");
    url.scheme() == "https"
        && url.host_str().is_some_and(of_apple)
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
}
