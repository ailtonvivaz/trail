//! The HTTP requests of the OpenStreetMap service.

use std::time::Duration;

use async_trait::async_trait;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MapHttpResponse {
    pub status: u16,
    pub body: Vec<u8>,
}

/// The service gave no answer.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct MapHttpError(pub String);

#[async_trait]
pub trait MapHttpClient: Send + Sync {
    /// A `GET` of `url` with `headers`. Any status is an answer.
    async fn get(&self, url: &str, headers: &[(&str, &str)]) -> Result<MapHttpResponse, MapHttpError>;
}

/// The live client.
pub struct ReqwestMapHttpClient(reqwest::Client);

impl ReqwestMapHttpClient {
    const TIMEOUT: Duration = Duration::from_secs(10);

    pub fn new() -> Result<Self, MapHttpError> {
        reqwest::Client::builder()
            .connect_timeout(Self::TIMEOUT)
            .read_timeout(Self::TIMEOUT)
            .build()
            .map(Self)
            .map_err(|error| MapHttpError(error.to_string()))
    }
}

#[async_trait]
impl MapHttpClient for ReqwestMapHttpClient {
    async fn get(&self, url: &str, headers: &[(&str, &str)]) -> Result<MapHttpResponse, MapHttpError> {
        // The error's URL carries what the person searched for, so it is dropped.
        let failure = |error: reqwest::Error| MapHttpError(error.without_url().to_string());
        let mut request = self.0.get(url);
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        let response = request.send().await.map_err(failure)?;
        let status = response.status().as_u16();
        let body = response.bytes().await.map_err(failure)?.to_vec();
        Ok(MapHttpResponse { status, body })
    }
}
