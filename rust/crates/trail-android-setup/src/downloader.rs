//! Downloads of SDK packages, from Google's repository alone.

use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Duration, SystemTime};

use async_trait::async_trait;
use reqwest::Url;
use reqwest::header::{IF_MODIFIED_SINCE, LAST_MODIFIED};
pub use trail_setup_download::{
    DownloadProgress, PackageBody, PackageDownload, PackageDownloadError as AndroidPackageDownloadError,
    PackageHttpTransport, PackageRequest, PackageResponse, ReqwestTransport,
};
use trail_setup_download::{PackageDownloader, client};

use crate::manifest::{RepositoryFetch, RepositoryResponse};

const REPOSITORY_TIMEOUT: Duration = Duration::from_secs(30);
const SKIN_TIMEOUT: Duration = Duration::from_secs(60);

/// Conditional GET of a repository XML (`If-Modified-Since`); 304 answers no body.
#[async_trait]
impl RepositoryFetch for ReqwestTransport {
    async fn fetch(
        &self,
        url: &str,
        if_modified_since: Option<SystemTime>,
    ) -> Result<RepositoryResponse, AndroidPackageDownloadError> {
        let failed = |error: reqwest::Error| AndroidPackageDownloadError::from_http(&error);
        let client = client(reqwest::Client::builder().timeout(REPOSITORY_TIMEOUT))?;
        let mut call = client.get(url);
        if let Some(date) = if_modified_since {
            call = call.header(IF_MODIFIED_SINCE, httpdate::fmt_http_date(date));
        }
        let response = call.send().await.map_err(failed)?;
        let last_modified = response
            .headers()
            .get(LAST_MODIFIED)
            .and_then(|value| value.to_str().ok())
            .and_then(|text| httpdate::parse_http_date(text).ok());
        match response.status().as_u16() {
            304 => Ok(RepositoryResponse { data: None, last_modified: last_modified.or(if_modified_since) }),
            200 => {
                let data = response.bytes().await.map_err(failed)?.to_vec();
                Ok(RepositoryResponse { data: Some(data), last_modified })
            }
            status => Err(AndroidPackageDownloadError::Unknown { detail: format!("HTTP {status}") }),
        }
    }
}

/// A plain GET that answers the whole body.
pub(crate) async fn get_all(url: Url) -> Result<Vec<u8>, AndroidPackageDownloadError> {
    let failed = |error: reqwest::Error| AndroidPackageDownloadError::from_http(&error);
    let client = client(reqwest::Client::builder().timeout(SKIN_TIMEOUT))?;
    let response = client.get(url).send().await.map_err(failed)?;
    if response.status().as_u16() != 200 {
        return Err(AndroidPackageDownloadError::Unknown { detail: format!("HTTP {}", response.status().as_u16()) });
    }
    Ok(response.bytes().await.map_err(failed)?.to_vec())
}

/// Downloads one SDK package, held to its size and SHA-1.
#[derive(Clone)]
pub struct AndroidPackageDownloader(PackageDownloader);

impl Default for AndroidPackageDownloader {
    fn default() -> Self {
        Self::new(Arc::new(ReqwestTransport), PackageDownloader::DEFAULT_CHUNK_SIZE)
    }
}

impl AndroidPackageDownloader {
    pub fn new(transport: Arc<dyn PackageHttpTransport>, chunk_size: usize) -> Self {
        Self(PackageDownloader::new(transport, chunk_size, is_sdk_repository))
    }

    /// Downloads (or resumes) into the partial path, verifies it and moves it to the destination.
    /// Dropping the future keeps the partial.
    pub async fn download(
        &self,
        download: &PackageDownload,
        progress: &DownloadProgress<'_>,
    ) -> Result<PathBuf, AndroidPackageDownloadError> {
        self.0.download(download, progress).await
    }
}

/// Only Google's SDK repository over https is a valid source.
fn is_sdk_repository(url: &Url) -> bool {
    url.scheme() == "https"
        && url.host_str().is_some_and(|host| host.eq_ignore_ascii_case("dl.google.com"))
        && url.port().is_none()
        && url.username().is_empty()
        && url.password().is_none()
        && url.path().starts_with("/android/repository/")
        && !url.path().split('/').any(|component| component == "..")
}
