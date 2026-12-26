//! A traffic's artifacts on disk: an append-only event journal plus bounded content-addressed
//! bodies, and the HAR archive folded from them.

use std::collections::HashMap;
use std::fmt;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard};

use serde::{Deserialize, Serialize};
use trail_base::TrailError;
use trail_logging::{Area, LogValue, Logger};

use crate::network::network_body_capture::{NetworkProxyObservation, NetworkTrafficLimits};
use crate::network::network_body_store::{NetworkBodyStore, NetworkBodyStoreError, NetworkBodyStoreLimits, sha256_hex};
use crate::network::network_har_exporter::{
    NetworkHARBody, NetworkHARExporter, NetworkHARExporterError, NetworkHARFlow, NetworkHARHeader, NetworkHARQueryItem,
    NetworkHARRequest, NetworkHARResponse, NetworkHARTimings,
};
use crate::support::swift_json;
use crate::support::text::{contains_control, is_trimmed};
use crate::support::url_components::UrlComponents;
use crate::tools::network_event_models::{
    NetworkBodyReference, NetworkBodySummary, NetworkEvent, NetworkEventKind, NetworkHeaders, NetworkTiming,
    NetworkTimingPhaseKind,
};

static LOG: Logger = Logger::new(Area::Daemon, "network-artifacts");

#[derive(Debug, Clone, PartialEq)]
pub enum NetworkTrafficArtifactError {
    InvalidTrafficID,
    TrafficNotFound {
        traffic_id: String,
    },
    CorruptManifest {
        reason: String,
    },
    CorruptEventLog {
        line: usize,
        reason: String,
    },
    InvalidBackfillLimit(i64),
    EventTooLarge {
        byte_count: usize,
    },
    TooManyEvents {
        count: usize,
    },
    IncompleteHAR {
        flow_id: String,
        field: String,
    },
    Io {
        operation: String,
        path: String,
        description: String,
    },
    /// A failure of the traffic's body store.
    BodyStore(NetworkBodyStoreError),
    /// A failure of the HAR encoder.
    HarExport(NetworkHARExporterError),
    /// An event or body summary that failed its own validation.
    Trail(TrailError),
}

impl fmt::Display for NetworkTrafficArtifactError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidTrafficID => f.write_str("invalidTrafficID"),
            Self::TrafficNotFound { traffic_id } => write!(f, "trafficNotFound(trafficID: {traffic_id:?})"),
            Self::CorruptManifest { reason } => write!(f, "corruptManifest(reason: {reason:?})"),
            Self::CorruptEventLog { line, reason } => write!(f, "corruptEventLog(line: {line}, reason: {reason:?})"),
            Self::InvalidBackfillLimit(limit) => write!(f, "invalidBackfillLimit({limit})"),
            Self::EventTooLarge { byte_count } => write!(f, "eventTooLarge(byteCount: {byte_count})"),
            Self::TooManyEvents { count } => write!(f, "tooManyEvents(count: {count})"),
            Self::IncompleteHAR { flow_id, field } => write!(f, "incompleteHAR(flowID: {flow_id:?}, field: {field:?})"),
            Self::Io { operation, path, description } => {
                write!(f, "io(operation: {operation:?}, path: {path:?}, description: {description:?})")
            }
            Self::BodyStore(error) => error.fmt(f),
            Self::HarExport(error) => error.fmt(f),
            Self::Trail(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for NetworkTrafficArtifactError {}

impl From<NetworkBodyStoreError> for NetworkTrafficArtifactError {
    fn from(error: NetworkBodyStoreError) -> Self {
        Self::BodyStore(error)
    }
}

impl From<NetworkHARExporterError> for NetworkTrafficArtifactError {
    fn from(error: NetworkHARExporterError) -> Self {
        Self::HarExport(error)
    }
}

impl From<TrailError> for NetworkTrafficArtifactError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

type ArtifactResult<T> = Result<T, NetworkTrafficArtifactError>;

/// Resolves opaque traffic identities to content-addressed on-disk artifact stores.
/// Traffic IDs never participate in paths directly.
pub struct NetworkTrafficArtifactRegistry {
    directory: PathBuf,
    stores: Mutex<HashMap<String, Arc<NetworkTrafficArtifactStore>>>,
}

impl NetworkTrafficArtifactRegistry {
    pub fn new(directory: impl AsRef<Path>) -> Self {
        Self { directory: trail_host::paths::standardized(directory.as_ref()), stores: Mutex::new(HashMap::new()) }
    }

    pub fn open_traffic(&self, traffic_id: &str) -> ArtifactResult<Arc<NetworkTrafficArtifactStore>> {
        let store = self.resolved_store(traffic_id)?;
        store.prepare(true)?;
        Ok(store)
    }

    pub fn existing_traffic(&self, traffic_id: &str) -> ArtifactResult<Arc<NetworkTrafficArtifactStore>> {
        let store = self.resolved_store(traffic_id)?;
        store.prepare(false)?;
        Ok(store)
    }

    fn resolved_store(&self, traffic_id: &str) -> ArtifactResult<Arc<NetworkTrafficArtifactStore>> {
        if !Self::is_valid_traffic_id(traffic_id) {
            return Err(NetworkTrafficArtifactError::InvalidTrafficID);
        }
        // Only the map is touched under this lock.
        let mut stores = self.stores.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(existing) = stores.get(traffic_id) {
            return Ok(existing.clone());
        }
        let digest = sha256_hex(traffic_id.as_bytes());
        let store = Arc::new(NetworkTrafficArtifactStore::new(traffic_id.to_owned(), self.directory.join(digest)));
        stores.insert(traffic_id.to_owned(), store.clone());
        Ok(store)
    }

    fn is_valid_traffic_id(value: &str) -> bool {
        !value.is_empty() && value.len() <= 255 && is_trimmed(value) && !contains_control(value)
    }
}

#[derive(Serialize, Deserialize)]
struct Manifest {
    version: i64,
    #[serde(rename = "trafficID")]
    traffic_id: String,
}

#[derive(Default)]
struct FoldedFlow {
    request: Option<NetworkEvent>,
    response: Option<NetworkEvent>,
    timing: Option<NetworkTiming>,
}

const MANIFEST_VERSION: i64 = 1;
const MANIFEST_FILENAME: &str = "traffic.json";
const EVENT_LOG_FILENAME: &str = "events.jsonl";
const MAXIMUM_EVENT_BYTES: usize = 4 * 1_024 * 1_024;
const MAXIMUM_BACKFILL_EVENTS: i64 = 5_000;
const MAXIMUM_EXPORT_EVENTS: usize = 100_000;
const BODY_LIMITS: NetworkBodyStoreLimits = NetworkBodyStoreLimits {
    maximum_captured_bytes_per_body: NetworkTrafficLimits::MAXIMUM_CAPTURED_BODY_BYTES,
    maximum_stored_bytes: 256 * 1_024 * 1_024,
    maximum_entry_count: 2_048,
};

/// Append-only event journal plus bounded content-addressed bodies for one traffic.
///
/// Every operation is synchronous file work done under one lock, in call order.
pub struct NetworkTrafficArtifactStore {
    pub traffic_id: String,
    directory: PathBuf,
    body_store: NetworkBodyStore,
    prepared: Mutex<bool>,
}

impl NetworkTrafficArtifactStore {
    pub fn new(traffic_id: String, directory: impl AsRef<Path>) -> Self {
        let directory = trail_host::paths::standardized(directory.as_ref());
        let body_store = NetworkBodyStore::new(directory.join("bodies"), BODY_LIMITS);
        Self { traffic_id, directory, body_store, prepared: Mutex::new(false) }
    }

    fn lock(&self) -> MutexGuard<'_, bool> {
        // The flag is set only after a complete preparation, so a panic leaves it accurate.
        self.prepared.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    pub fn prepare(&self, create_if_missing: bool) -> ArtifactResult<()> {
        let mut prepared = self.lock();
        self.prepare_locked(&mut prepared, create_if_missing)
    }

    fn prepare_locked(&self, prepared: &mut bool, create_if_missing: bool) -> ArtifactResult<()> {
        if *prepared {
            return Ok(());
        }
        if !self.directory.exists() {
            if !create_if_missing {
                return Err(self.not_found());
            }
            self.create_traffic_directory()?;
        }

        let manifest_path = self.directory.join(MANIFEST_FILENAME);
        if manifest_path.exists() {
            let data = perform_io("read-traffic-manifest", &manifest_path, || std::fs::read(&manifest_path))?;
            let manifest: Manifest = serde_json::from_slice(&data)
                .map_err(|error| NetworkTrafficArtifactError::CorruptManifest { reason: error.to_string() })?;
            if manifest.version != MANIFEST_VERSION || manifest.traffic_id != self.traffic_id {
                return Err(NetworkTrafficArtifactError::CorruptManifest { reason: "identity-mismatch".into() });
            }
        } else {
            if !create_if_missing {
                return Err(self.not_found());
            }
            let data = swift_json::to_vec(&Manifest { version: MANIFEST_VERSION, traffic_id: self.traffic_id.clone() })
                .map_err(|error| NetworkTrafficArtifactError::CorruptManifest { reason: error.to_string() })?;
            host_io("write-traffic-manifest", &manifest_path, || {
                trail_host::secure_fs::write_private_file(&manifest_path, &data)
            })?;
        }

        let event_log_path = self.directory.join(EVENT_LOG_FILENAME);
        if !event_log_path.exists() {
            if !create_if_missing {
                return Err(self.not_found());
            }
            host_io("create-event-log", &event_log_path, || {
                trail_host::secure_fs::write_private_file(&event_log_path, &[])
            })?;
        }
        self.recover_trailing_event_if_needed(&event_log_path)?;
        // A restart may repair only an interrupted final append. Corruption in any durable line
        // is terminal and must be surfaced before new events are appended behind it.
        self.read_events(Some(1))?;
        self.body_store.statistics()?;
        *prepared = true;
        Ok(())
    }

    /// Creates the traffic folder and every missing folder above it, each private to the user.
    fn create_traffic_directory(&self) -> ArtifactResult<()> {
        let mut missing: Vec<&Path> = self.directory.ancestors().take_while(|ancestor| !ancestor.exists()).collect();
        missing.reverse();
        for directory in missing {
            host_io("create-traffic-directory", &self.directory, || {
                trail_host::secure_fs::create_private_directory(directory)
            })?;
        }
        Ok(())
    }

    fn not_found(&self) -> NetworkTrafficArtifactError {
        NetworkTrafficArtifactError::TrafficNotFound { traffic_id: self.traffic_id.clone() }
    }

    /// Stores the observation's body, then appends its event pointing at it.
    pub fn persist(&self, observation: &NetworkProxyObservation) -> ArtifactResult<NetworkEvent> {
        let mut prepared = self.lock();
        self.prepare_locked(&mut prepared, true)?;
        let event = match &observation.captured_body {
            Some(captured_body) => {
                let reference = self.body_store.store(
                    &captured_body.data,
                    Some(captured_body.byte_count),
                    captured_body.media_type.clone(),
                    captured_body.charset.clone(),
                    captured_body.content_encoding.clone(),
                    captured_body.filename.clone(),
                )?;
                replacing_body(&observation.event, captured_body.summary(Some(reference))?)?
            }
            None => observation.event.clone(),
        };
        self.append(&event)?;
        Ok(event)
    }

    pub fn read_body(&self, reference: &NetworkBodyReference) -> ArtifactResult<Vec<u8>> {
        let mut prepared = self.lock();
        self.prepare_locked(&mut prepared, false)?;
        Ok(self.body_store.read(reference)?)
    }

    pub fn backfill(&self, limit: i64) -> ArtifactResult<Vec<NetworkEvent>> {
        if !(1..=MAXIMUM_BACKFILL_EVENTS).contains(&limit) {
            return Err(NetworkTrafficArtifactError::InvalidBackfillLimit(limit));
        }
        let mut prepared = self.lock();
        self.prepare_locked(&mut prepared, false)?;
        self.read_events(Some(limit as usize))
    }

    pub fn export_har(&self) -> ArtifactResult<Vec<u8>> {
        let mut prepared = self.lock();
        self.prepare_locked(&mut prepared, false)?;
        let events = self.read_events(None)?;
        let mut order: Vec<String> = Vec::new();
        let mut flows: HashMap<String, FoldedFlow> = HashMap::new();
        for event in events {
            let flow = flows.entry(event.flow_id.clone()).or_insert_with(|| {
                order.push(event.flow_id.clone());
                FoldedFlow::default()
            });
            match event.kind {
                NetworkEventKind::Request => {
                    if flow.request.is_none() {
                        flow.request = Some(event);
                    }
                }
                NetworkEventKind::Response => flow.response = Some(event),
                NetworkEventKind::Timing => flow.timing = event.timing,
                NetworkEventKind::Error => {}
            }
        }

        let mut har_flows: Vec<NetworkHARFlow> = Vec::new();
        for flow_id in order {
            let Some(flow) = flows.get(&flow_id) else { continue };
            let (Some(request), Some(response)) = (&flow.request, &flow.response) else { continue };
            har_flows.push(self.make_har_flow(&flow_id, request, response, flow.timing.as_ref())?);
        }
        Ok(NetworkHARExporter::export(&har_flows)?)
    }

    fn append(&self, event: &NetworkEvent) -> ArtifactResult<()> {
        let mut line = swift_json::to_vec(event)
            .map_err(|error| NetworkTrafficArtifactError::CorruptEventLog { line: 0, reason: error.to_string() })?;
        if line.len() > MAXIMUM_EVENT_BYTES {
            return Err(NetworkTrafficArtifactError::EventTooLarge { byte_count: line.len() });
        }
        line.push(b'\n');
        let path = self.directory.join(EVENT_LOG_FILENAME);
        perform_io("append-event", &path, || {
            let mut file = std::fs::OpenOptions::new().append(true).open(&path)?;
            file.write_all(&line)?;
            file.sync_all()
        })
    }

    fn read_events(&self, tail_limit: Option<usize>) -> ArtifactResult<Vec<NetworkEvent>> {
        let path = self.directory.join(EVENT_LOG_FILENAME);
        let mut file = perform_io("read-events", &path, || std::fs::File::open(&path))?;
        let mut pending: Vec<u8> = Vec::new();
        let mut events: std::collections::VecDeque<NetworkEvent> = std::collections::VecDeque::new();
        let mut line_number = 0usize;
        let mut decoded_count = 0usize;
        let mut chunk = vec![0u8; 64 * 1_024];
        loop {
            let read = perform_io("read-events", &path, || file.read(&mut chunk))?;
            if read == 0 {
                break;
            }
            pending.extend_from_slice(&chunk[..read]);
            let mut consumed = 0;
            while let Some(offset) = pending[consumed..].iter().position(|byte| *byte == b'\n') {
                let line = &pending[consumed..consumed + offset];
                consumed += offset + 1;
                line_number += 1;
                if line.is_empty() {
                    return Err(NetworkTrafficArtifactError::CorruptEventLog {
                        line: line_number,
                        reason: "empty-line".into(),
                    });
                }
                let event: NetworkEvent = serde_json::from_slice(line).map_err(|error| {
                    NetworkTrafficArtifactError::CorruptEventLog { line: line_number, reason: error.to_string() }
                })?;
                decoded_count += 1;
                if tail_limit.is_none() && decoded_count > MAXIMUM_EXPORT_EVENTS {
                    return Err(NetworkTrafficArtifactError::TooManyEvents { count: decoded_count });
                }
                events.push_back(event);
                if let Some(tail_limit) = tail_limit {
                    while events.len() > tail_limit {
                        events.pop_front();
                    }
                }
            }
            pending.drain(..consumed);
            if pending.len() > MAXIMUM_EVENT_BYTES {
                return Err(NetworkTrafficArtifactError::EventTooLarge { byte_count: pending.len() });
            }
        }
        if !pending.is_empty() {
            return Err(NetworkTrafficArtifactError::CorruptEventLog {
                line: line_number + 1,
                reason: "unterminated-event".into(),
            });
        }
        Ok(events.into())
    }

    fn recover_trailing_event_if_needed(&self, path: &Path) -> ArtifactResult<()> {
        let metadata = perform_io("inspect-event-log", path, || std::fs::symlink_metadata(path))?;
        if !metadata.file_type().is_file() {
            return Err(NetworkTrafficArtifactError::CorruptEventLog { line: 0, reason: "invalid-file".into() });
        }
        let file_size = metadata.len();
        if file_size == 0 {
            return Ok(());
        }
        let mut file = perform_io("open-event-log-recovery", path, || {
            std::fs::OpenOptions::new().read(true).write(true).open(path)
        })?;
        let recovered_size = perform_io("recover-event-log", path, || {
            file.seek(SeekFrom::Start(file_size - 1))?;
            let mut last = [0u8; 1];
            if file.read(&mut last)? == 1 && last[0] == b'\n' {
                return Ok(None);
            }
            let mut search_end = file_size;
            let mut recovered_size = 0u64;
            while search_end > 0 {
                let search_start = search_end.saturating_sub(64 * 1_024);
                file.seek(SeekFrom::Start(search_start))?;
                let mut chunk = vec![0u8; (search_end - search_start) as usize];
                file.read_exact(&mut chunk)?;
                if let Some(newline) = chunk.iter().rposition(|byte| *byte == b'\n') {
                    recovered_size = search_start + newline as u64 + 1;
                    break;
                }
                search_end = search_start;
            }
            file.set_len(recovered_size)?;
            file.sync_all()?;
            Ok(Some(recovered_size))
        })?;
        if let Some(recovered_size) = recovered_size {
            LOG.debug(
                "Recovered an interrupted Network event-log append",
                &[
                    ("traffic", LogValue::id(&self.traffic_id)),
                    ("discarded.bytes", LogValue::public(file_size - recovered_size)),
                ],
            );
        }
        Ok(())
    }

    fn make_har_flow(
        &self,
        flow_id: &str,
        request: &NetworkEvent,
        response: &NetworkEvent,
        timing: Option<&NetworkTiming>,
    ) -> ArtifactResult<NetworkHARFlow> {
        let incomplete = |field: &str| NetworkTrafficArtifactError::IncompleteHAR {
            flow_id: flow_id.to_owned(),
            field: field.to_owned(),
        };
        let (Some(method), Some(url), Some(request_headers)) = (&request.method, &request.url, &request.headers) else {
            return Err(incomplete("request"));
        };
        let (Some(status), Some(response_headers)) = (response.status, &response.headers) else {
            return Err(incomplete("response"));
        };

        let request_body = self.har_body(request.body.as_ref(), flow_id, "request")?;
        let response_body = self
            .har_body(response.body.as_ref(), flow_id, "response")?
            .unwrap_or_else(|| NetworkHARBody::new(Vec::new(), "application/octet-stream"));
        let measured_total = match timing.and_then(|timing| timing.total_milliseconds) {
            Some(total) => total,
            None => match (request.monotonic_nanoseconds, response.monotonic_nanoseconds) {
                (Some(requested), Some(responded)) if responded >= requested => {
                    (responded - requested) as f64 / 1_000_000.0
                }
                _ => 0.0,
            },
        };
        let phase = |kind: NetworkTimingPhaseKind| {
            timing
                .and_then(|timing| timing.phases.iter().find(|phase| phase.kind == kind))
                .map(|phase| phase.duration_milliseconds)
        };
        let upload = phase(NetworkTimingPhaseKind::Upload).unwrap_or(0.0);
        let download = phase(NetworkTimingPhaseKind::Download).unwrap_or(0.0);
        let explicit_wait = phase(NetworkTimingPhaseKind::Wait);
        let residual_wait = f64::max(0.0, measured_total - upload - download);
        let wait = f64::max(explicit_wait.unwrap_or(0.0), residual_wait);
        let total = f64::max(measured_total, upload + wait + download);
        let truncated_sides: Vec<&str> = [
            request.body.as_ref().is_some_and(|body| body.truncated).then_some("request"),
            response.body.as_ref().is_some_and(|body| body.truncated).then_some("response"),
        ]
        .into_iter()
        .flatten()
        .collect();

        let mut har_request =
            NetworkHARRequest::new(method.clone(), url.clone(), "HTTP/1.1", har_headers(request_headers))
                .with_body(request_body, Some(request.body.as_ref().map_or(0, |body| body.byte_count)));
        har_request.query_string = har_query_items(url);
        let mut har_response = NetworkHARResponse::new(
            status,
            response.status_text.clone().unwrap_or_default(),
            "HTTP/1.1",
            har_headers(response_headers),
            response_body,
            Some(response.body.as_ref().map_or(0, |body| body.byte_count)),
        );
        har_response.redirect_url =
            response_headers.get("location").and_then(|values| values.first()).cloned().unwrap_or_default();
        let mut flow = NetworkHARFlow::new(
            flow_id,
            request.observed_at.clone(),
            total,
            har_request,
            har_response,
            NetworkHARTimings::new(upload, wait, download),
        );
        if !truncated_sides.is_empty() {
            flow.comment = Some(format!("Trail retained a bounded {} body prefix.", truncated_sides.join(" and ")));
        }
        Ok(flow)
    }

    fn har_body(
        &self,
        summary: Option<&NetworkBodySummary>,
        flow_id: &str,
        side: &str,
    ) -> ArtifactResult<Option<NetworkHARBody>> {
        let Some(summary) = summary else { return Ok(None) };
        let Some(reference) = &summary.reference else {
            return Err(NetworkTrafficArtifactError::IncompleteHAR {
                flow_id: flow_id.to_owned(),
                field: format!("{side}.body.reference"),
            });
        };
        let data = self.body_store.read(reference)?;
        Ok(Some(NetworkHARBody {
            data,
            media_type: reference.media_type.clone().unwrap_or_else(|| "application/octet-stream".to_owned()),
            charset: reference.charset.clone(),
            content_encoding: reference.content_encoding.clone(),
            filename: reference.filename.clone(),
        }))
    }
}

fn har_headers(headers: &NetworkHeaders) -> Vec<NetworkHARHeader> {
    headers
        .iter()
        .flat_map(|(name, values)| values.iter().map(|value| NetworkHARHeader::new(name.clone(), value.clone())))
        .collect()
}

fn har_query_items(url: &str) -> Vec<NetworkHARQueryItem> {
    UrlComponents::parse(url)
        .and_then(|components| components.query_items())
        .map(|items| {
            items.into_iter().map(|item| NetworkHARQueryItem::new(item.name, item.value.unwrap_or_default())).collect()
        })
        .unwrap_or_default()
}

fn replacing_body(event: &NetworkEvent, body: NetworkBodySummary) -> ArtifactResult<NetworkEvent> {
    match event.kind {
        NetworkEventKind::Request => {
            let (Some(method), Some(url), Some(headers)) = (&event.method, &event.url, &event.headers) else {
                return Err(NetworkTrafficArtifactError::CorruptEventLog {
                    line: 0,
                    reason: "malformed-request".into(),
                });
            };
            Ok(NetworkEvent::request(
                event.flow_id.clone(),
                event.observed_at.clone(),
                event.monotonic_nanoseconds,
                method.clone(),
                url.clone(),
                headers.clone(),
                Some(body),
            )?)
        }
        NetworkEventKind::Response => {
            let (Some(status), Some(headers)) = (event.status, &event.headers) else {
                return Err(NetworkTrafficArtifactError::CorruptEventLog {
                    line: 0,
                    reason: "malformed-response".into(),
                });
            };
            Ok(NetworkEvent::response(
                event.flow_id.clone(),
                event.observed_at.clone(),
                event.monotonic_nanoseconds,
                status,
                event.status_text.clone(),
                headers.clone(),
                Some(body),
            )?)
        }
        NetworkEventKind::Timing | NetworkEventKind::Error => {
            Err(NetworkTrafficArtifactError::CorruptEventLog { line: 0, reason: "body-on-non-payload-event".into() })
        }
    }
}

fn perform_io<T>(operation: &str, path: &Path, body: impl FnOnce() -> std::io::Result<T>) -> ArtifactResult<T> {
    body().map_err(|error| NetworkTrafficArtifactError::Io {
        operation: operation.to_owned(),
        path: path.display().to_string(),
        description: error.to_string(),
    })
}

fn host_io<T>(operation: &str, path: &Path, body: impl FnOnce() -> trail_host::Result<T>) -> ArtifactResult<T> {
    body().map_err(|error| NetworkTrafficArtifactError::Io {
        operation: operation.to_owned(),
        path: path.display().to_string(),
        description: error.to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::network::network_body_capture::NetworkTrafficdBody;
    use crate::tools::network_event_models::NetworkTimingPhase;

    fn headers(pairs: &[(&str, &str)]) -> NetworkHeaders {
        pairs.iter().map(|(name, value)| ((*name).to_owned(), vec![(*value).to_owned()])).collect()
    }

    fn captured(
        data: &[u8],
        byte_count: i64,
        content_type: &str,
        media_type: &str,
        charset: Option<&str>,
    ) -> NetworkTrafficdBody {
        NetworkTrafficdBody {
            data: data.to_vec(),
            byte_count,
            content_type: Some(content_type.into()),
            media_type: Some(media_type.into()),
            charset: charset.map(str::to_owned),
            content_encoding: None,
            filename: None,
        }
    }

    fn request_event(index: u64) -> NetworkEvent {
        NetworkEvent::request(
            format!("flow-{index}"),
            "2026-08-04T12:00:00.000Z",
            Some(index),
            "GET",
            format!("https://example.test/{index}"),
            NetworkHeaders::new(),
            None,
        )
        .unwrap()
    }

    fn only_child(root: &Path) -> PathBuf {
        let children: Vec<PathBuf> = std::fs::read_dir(root).unwrap().map(|entry| entry.unwrap().path()).collect();
        assert_eq!(children.len(), 1);
        children.into_iter().next().unwrap()
    }

    #[test]
    fn persists_complete_body_references_and_recovers_them_after_restart() {
        let root = tempfile::tempdir().unwrap();
        let mut body = captured(b"prefix", 42, "text/plain; charset=utf-8", "text/plain", Some("utf-8"));
        body.content_encoding = Some("gzip".into());
        body.filename = Some("request.txt".into());
        let event = NetworkEvent::request(
            "flow-body",
            "2026-08-04T12:00:00.000Z",
            Some(10),
            "POST",
            "https://example.test/upload",
            headers(&[("content-type", "text/plain; charset=utf-8")]),
            Some(body.summary(None).unwrap()),
        )
        .unwrap();

        let registry = NetworkTrafficArtifactRegistry::new(root.path());
        let store = registry.open_traffic("traffic-body").unwrap();
        let persisted = store.persist(&NetworkProxyObservation::new(event, Some(body.clone()))).unwrap();
        let reference = persisted.body.as_ref().unwrap().reference.clone().unwrap();
        assert_eq!(reference.byte_count, 42);
        assert_eq!(reference.captured_count, 6);
        assert_eq!(reference.media_type.as_deref(), Some("text/plain"));
        assert_eq!(reference.charset.as_deref(), Some("utf-8"));
        assert_eq!(reference.content_encoding.as_deref(), Some("gzip"));
        assert_eq!(reference.filename.as_deref(), Some("request.txt"));
        assert!(reference.truncated);

        let restarted_registry = NetworkTrafficArtifactRegistry::new(root.path());
        let restarted = restarted_registry.existing_traffic("traffic-body").unwrap();
        assert_eq!(restarted.read_body(&reference).unwrap(), body.data);
        let backfill = restarted.backfill(10).unwrap();
        assert_eq!(backfill, vec![persisted]);
        assert_eq!(backfill[0].body.as_ref().unwrap().reference.as_ref(), Some(&reference));
    }

    #[test]
    fn backfill_is_tail_bounded_and_a_partial_final_append_is_repaired() {
        let root = tempfile::tempdir().unwrap();
        let registry = NetworkTrafficArtifactRegistry::new(root.path());
        let store = registry.open_traffic("traffic-recovery").unwrap();
        for index in 1..=3 {
            store.persist(&request_event(index).into()).unwrap();
        }
        let event_log = only_child(root.path()).join("events.jsonl");
        let mut file = std::fs::OpenOptions::new().append(true).open(&event_log).unwrap();
        file.write_all(br#"{"interrupted":"#).unwrap();
        drop(file);

        let restarted_registry = NetworkTrafficArtifactRegistry::new(root.path());
        let restarted = restarted_registry.existing_traffic("traffic-recovery").unwrap();
        let backfill = restarted.backfill(2).unwrap();
        assert_eq!(backfill.iter().map(|event| event.flow_id.as_str()).collect::<Vec<_>>(), ["flow-2", "flow-3"]);
        assert_eq!(std::fs::read(&event_log).unwrap().last(), Some(&b'\n'));
        assert_eq!(restarted.backfill(0).unwrap_err(), NetworkTrafficArtifactError::InvalidBackfillLimit(0));
        assert_eq!(restarted.backfill(5_001).unwrap_err(), NetworkTrafficArtifactError::InvalidBackfillLimit(5_001));
    }

    #[test]
    fn restart_rejects_corruption_in_a_durable_event_log_line() {
        let root = tempfile::tempdir().unwrap();
        let registry = NetworkTrafficArtifactRegistry::new(root.path());
        let store = registry.open_traffic("traffic-corrupt").unwrap();
        store.persist(&request_event(1).into()).unwrap();
        store.persist(&request_event(2).into()).unwrap();

        let event_log = only_child(root.path()).join("events.jsonl");
        let text = std::fs::read_to_string(&event_log).unwrap();
        let mut lines: Vec<&str> = text.split('\n').collect();
        lines[0] = r#"{"broken":true}"#;
        std::fs::write(&event_log, lines.join("\n")).unwrap();

        let restarted_registry = NetworkTrafficArtifactRegistry::new(root.path());
        assert!(matches!(
            restarted_registry.existing_traffic("traffic-corrupt"),
            Err(NetworkTrafficArtifactError::CorruptEventLog { line: 1, .. })
        ));
    }

    #[test]
    fn har_is_derived_from_the_persisted_event_journal_and_body_store() {
        let root = tempfile::tempdir().unwrap();
        let registry = NetworkTrafficArtifactRegistry::new(root.path());
        let store = registry.open_traffic("traffic-har").unwrap();
        let request_body =
            captured(b"name=trail", 10, "application/x-www-form-urlencoded", "application/x-www-form-urlencoded", None);
        let response_body =
            captured(br#"{"ok":true}"#, 11, "application/json; charset=utf-8", "application/json", Some("utf-8"));
        store
            .persist(&NetworkProxyObservation::new(
                NetworkEvent::request(
                    "flow-har",
                    "2026-08-04T12:00:00.000Z",
                    Some(1_000_000),
                    "POST",
                    "https://example.test/items?a=1&a=2",
                    headers(&[("content-type", "application/x-www-form-urlencoded")]),
                    Some(request_body.summary(None).unwrap()),
                )
                .unwrap(),
                Some(request_body),
            ))
            .unwrap();
        store
            .persist(&NetworkProxyObservation::new(
                NetworkEvent::response(
                    "flow-har",
                    "2026-08-04T12:00:00.009Z",
                    Some(10_000_000),
                    201,
                    Some("Created".into()),
                    headers(&[("content-type", "application/json; charset=utf-8")]),
                    Some(response_body.summary(None).unwrap()),
                )
                .unwrap(),
                Some(response_body),
            ))
            .unwrap();
        let timing = NetworkTiming::new(
            Some(9.0),
            vec![
                NetworkTimingPhase::new(NetworkTimingPhaseKind::Upload, 0.0, 2.0).unwrap(),
                NetworkTimingPhase::new(NetworkTimingPhaseKind::Wait, 2.0, 4.0).unwrap(),
                NetworkTimingPhase::new(NetworkTimingPhaseKind::Download, 6.0, 3.0).unwrap(),
            ],
        )
        .unwrap();
        store
            .persist(
                &NetworkEvent::timing("flow-har", "2026-08-04T12:00:00.009Z", Some(10_000_000), timing).unwrap().into(),
            )
            .unwrap();

        let har: serde_json::Value = serde_json::from_slice(&store.export_har().unwrap()).unwrap();
        let entry = &har["log"]["entries"][0];
        assert_eq!(entry["_trailFlowId"], "flow-har");
        assert_eq!(entry["time"], 9);
        assert_eq!(entry["request"]["bodySize"], 10);
        let query: Vec<&str> = entry["request"]["queryString"]
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["value"].as_str().unwrap())
            .collect();
        assert_eq!(query, ["1", "2"]);
        assert_eq!(entry["response"]["bodySize"], 11);
    }

    #[test]
    fn opaque_traffic_identifiers_cannot_escape_the_artifact_root() {
        let root = tempfile::tempdir().unwrap();
        let registry = NetworkTrafficArtifactRegistry::new(root.path());
        registry.open_traffic("../../outside").unwrap();

        let child = only_child(root.path());
        let name = child.file_name().unwrap().to_str().unwrap().to_owned();
        assert_eq!(name.len(), 64);
        assert!(name.chars().all(|character| character.is_ascii_hexdigit()));
        assert!(child.join("traffic.json").exists());
        assert_eq!(
            std::fs::read_to_string(child.join("traffic.json")).unwrap(),
            r#"{"trafficID":"..\/..\/outside","version":1}"#
        );
        assert_eq!(registry.open_traffic(" padded").err(), Some(NetworkTrafficArtifactError::InvalidTrafficID));
        assert!(matches!(
            NetworkTrafficArtifactRegistry::new(root.path()).existing_traffic("missing"),
            Err(NetworkTrafficArtifactError::TrafficNotFound { .. })
        ));
    }
}
