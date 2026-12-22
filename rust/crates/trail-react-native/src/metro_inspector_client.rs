use crate::log::LOG;
use crate::react_native_models::{MetroEndpoint, MetroTarget};
use async_trait::async_trait;
use std::sync::Arc;
use std::time::Duration;
use trail_logging::LogValue;

/// A request to Metro that got no answer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MetroHttpError(pub String);

impl std::fmt::Display for MetroHttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for MetroHttpError {}

/// Minimal HTTP seam so the Metro client can be tested without a server.
#[async_trait]
pub trait MetroHttpFetching: Send + Sync {
    /// GET without an `Origin`; returns body and status, fails on transport failure.
    async fn get(&self, url: &str) -> Result<(Vec<u8>, u16), MetroHttpError>;
}

/// HTTP to Metro: short timeout, and never through a system proxy (Trail's own MITM proxy must not
/// see its traffic to Metro).
///
/// No `Origin`: the React Native CLI's Metro answers 500 "Unauthorized request" to an origin it
/// does not expect (`http://127.0.0.1:<port>` included), while a request without one — a
/// non-browser client — passes on both Metro and Expo. Only the debugger WebSocket sends an
/// origin, the one Expo requires (`CdpConnection::open`).
#[derive(Clone)]
pub struct ReqwestMetroHttp {
    client: Result<reqwest::Client, MetroHttpError>,
}

impl Default for ReqwestMetroHttp {
    fn default() -> Self {
        Self::new(Duration::from_millis(500), Duration::from_secs(1))
    }
}

impl ReqwestMetroHttp {
    /// `idle` bounds connecting and each wait for bytes, `total` the whole request.
    pub fn new(idle: Duration, total: Duration) -> Self {
        let client = reqwest::Client::builder()
            .no_proxy()
            .connect_timeout(idle)
            .read_timeout(idle)
            .timeout(total)
            .build()
            .map_err(|error| MetroHttpError(error.to_string()));
        Self { client }
    }

    pub(crate) fn client(&self) -> Result<&reqwest::Client, MetroHttpError> {
        self.client.as_ref().map_err(Clone::clone)
    }
}

pub(crate) async fn answer(request: reqwest::RequestBuilder) -> Result<(Vec<u8>, u16), MetroHttpError> {
    let failed = |error: reqwest::Error| MetroHttpError(error.to_string());
    let response = request.send().await.map_err(failed)?;
    let status = response.status().as_u16();
    let body = response.bytes().await.map_err(failed)?;
    Ok((body.to_vec(), status))
}

#[async_trait]
impl MetroHttpFetching for ReqwestMetroHttp {
    async fn get(&self, url: &str) -> Result<(Vec<u8>, u16), MetroHttpError> {
        answer(self.client()?.get(url)).await
    }
}

/// Reads Metro's inspector endpoints. Stateless and cheap: no debugger session is opened, so
/// detection never takes a debugger slot from the developer.
#[derive(Clone)]
pub struct MetroInspectorClient {
    http: Arc<dyn MetroHttpFetching>,
}

impl Default for MetroInspectorClient {
    fn default() -> Self {
        Self::new(Arc::new(ReqwestMetroHttp::default()))
    }
}

impl MetroInspectorClient {
    pub fn new(http: Arc<dyn MetroHttpFetching>) -> Self {
        Self { http }
    }

    /// The targets Metro lists, or `None` when nothing Metro-like answers at this endpoint.
    pub async fn targets(&self, endpoint: &MetroEndpoint) -> Option<Vec<MetroTarget>> {
        match self.read(endpoint).await {
            Ok(targets) => targets,
            Err(error) => {
                // Expected when no Metro is running; the caller reports `noMetro`.
                LOG.debug(
                    "Metro not reachable",
                    &[("endpoint", LogValue::private(endpoint)), ("cause", LogValue::private(&error))],
                );
                None
            }
        }
    }

    async fn read(&self, endpoint: &MetroEndpoint) -> Result<Option<Vec<MetroTarget>>, MetroHttpError> {
        let (status, code) = self.http.get(&endpoint.url("status")).await?;
        if code != 200 || !String::from_utf8_lossy(&status).contains("packager-status:running") {
            return Ok(None);
        }
        let (list, code) = self.http.get(&endpoint.url("json/list")).await?;
        if code != 200 {
            return Ok(None);
        }
        serde_json::from_slice(&list).map(Some).map_err(|error| MetroHttpError(error.to_string()))
    }
}
