//! The engine is the sole app supervisor. Persist the authority and original intent before
//! dispatch. Never infer ownership from a process ID or retry a gesture.
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use trail_base::{DeviceId, SharedClock, TrailError, TrailErrorCode, TrailResult, monotonic_deadline};
use trail_host::DaemonSecureFile;
use trail_instance::{cleanup_required, disconnected, invalid_reply, uncertain};
use trail_logging::{Area, LogValue, Logger};

use crate::channel::{Engine, Target, VERSION, hex};

static LOG: Logger = Logger::new(Area::Runtime, "ios-app-instance");
const RENEW: Duration = Duration::from_secs(10);
const PROBE: Duration = Duration::from_millis(100);

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct Record {
    owner: String,
    launch: String,
    name: String,
    pub bundle: String,
    pub build: String,
    target: Option<Target>,
    renew: Option<String>,
    driver: Option<String>,
    action: Option<String>,
    dispose: Option<(String, String)>,
}

/// A single owner authorizes just this target. Its engine root is separate from the
/// recovery record and never traversed, copied or removed by the client.
#[derive(Clone)]
pub(crate) struct Journal {
    path: PathBuf,
    record: Arc<Mutex<Record>>,
}

impl Journal {
    pub fn read(path: PathBuf) -> TrailResult<Option<Self>> {
        match path.symlink_metadata() {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Ok(metadata) if metadata.is_file() => {}
            _ => return Err(cleanup_required()),
        }
        let data = DaemonSecureFile::read_user_only(&path, 16 * 1024).map_err(|_| cleanup_required())?;
        let record: Record = serde_json::from_slice(&data).map_err(|_| cleanup_required())?;
        trail_instance::check_owner(&path, &record.name)?;
        if !hex(&record.owner, 64)
            || !hex(&record.launch, 32)
            || !hex(&record.build, 64)
            || !hex(&record.name, 32)
            || record.target.as_ref().is_some_and(|t| !hex(&t.instance, 32) || !hex(&t.generation, 32))
            || record.driver.as_ref().is_some_and(|v| !hex(v, 64))
            || record.action.as_ref().is_some_and(|v| !hex(v, 32))
            || record.renew.as_ref().is_some_and(|v| !hex(v, 32))
            || record.dispose.as_ref().is_some_and(|(grant, ticket)| !hex(grant, 64) || !hex(ticket, 32))
        {
            return Err(cleanup_required());
        }
        Ok(Some(Self { path, record: Arc::new(Mutex::new(record)) }))
    }

    /// The private folder of the owner records.
    pub(crate) fn directory(&self) -> TrailResult<&Path> {
        self.path.parent().ok_or_else(cleanup_required)
    }

    fn update(&self, apply: impl FnOnce(&mut Record)) -> TrailResult<()> {
        let mut current = self.record.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut next = current.clone();
        apply(&mut next);
        let bytes = serde_json::to_vec(&next).map_err(|_| cleanup_required())?;
        DaemonSecureFile::write_atomically(&bytes, &self.path).map_err(|_| cleanup_required())?;
        *current = next;
        Ok(())
    }

    pub fn record(&self) -> Record {
        self.record.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone()
    }

    pub fn save_action(&self, ticket: String) -> TrailResult<()> {
        self.update(|record| record.action = Some(ticket))
    }

    fn remove(&self) -> TrailResult<()> {
        DaemonSecureFile::remove_if_present(&self.path).map_err(|_| cleanup_required())
    }
}

impl Record {
    fn check_status(&self, target: &Target, status: &Value) -> TrailResult<()> {
        if !target.matches(status)
            || status["build"] != self.build
            || status["bundle"] != self.bundle
            || status["engine_version"] != VERSION
            || (status["storage"] != "disposed" && status["name"] != self.name)
        {
            return Err(invalid_reply("instance_identity"));
        }
        Ok(())
    }
}

pub(crate) async fn prepare(engine: &Engine, path: &Path, id: &DeviceId, file: PathBuf) -> TrailResult<Journal> {
    let mut secret = [0_u8; 32];
    getrandom::fill(&mut secret).map_err(|_| unavailable_owner())?;
    let owner: String = secret.iter().map(|b| format!("{b:02x}")).collect();
    let inspection = engine.manage(&owner, None, "inspect", "", json!({"path":path})).await?;
    let (build, bundle) = inspection_identity(&inspection)?;
    let launch = engine.reserve(&owner).await?;
    let record = Record {
        owner,
        launch,
        name: id.native_identifier().to_owned(),
        bundle,
        build,
        target: None,
        renew: None,
        driver: None,
        action: None,
        dispose: None,
    };
    let journal = Journal { path: file, record: Arc::new(Mutex::new(record)) };
    journal.update(|_| {})?;
    Ok(journal)
}

fn unavailable_owner() -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "Could not create a private app instance credential.")
}

fn inspection_identity(value: &Value) -> TrailResult<(String, String)> {
    if value["platform"] != "ios-simulator" || value["architecture"] != "arm64" {
        return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Use an arm64 iOS Simulator app build."));
    }
    let build = value["build"].as_str().filter(|s| hex(s, 64)).ok_or_else(|| invalid_reply("build_identity"))?;
    let bundle = value["bundle"].as_str().filter(|s| !s.is_empty()).ok_or_else(|| invalid_reply("build_identity"))?;
    Ok((build.to_owned(), bundle.to_owned()))
}

pub(crate) fn cancelled() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "Opening the app instance was cancelled.")
}

fn launch_arguments(path: &Path, record: &Record, options: trail_instance::LaunchOptions) -> Value {
    let mut args = json!({"path":path,"build":record.build,"name":record.name,"offline":true});
    if let Some(port) = options.loopback_port {
        args["loopback_port"] = port.get().into();
        if options.metro {
            args["metro_port"] = port.get().into();
        }
    }
    args
}

pub(super) fn check_launch_policy(status: &Value, options: trail_instance::LaunchOptions) -> TrailResult<()> {
    if !options.capture_audio && status["capture_audio"] == true {
        return Err(invalid_reply("instance_audio_policy"));
    }
    let port = &status["loopback_port"];
    let matched = match options.loopback_port {
        Some(requested) => port.as_u64() == Some(u64::from(requested.get())),
        None => port.is_null(),
    };
    if status["loopback_proxy"] == true
        || (!status["metro_port"].is_null() && (!options.metro || &status["metro_port"] != port))
    {
        return Err(invalid_reply("instance_metro_policy"));
    }
    if status["offline"] != true || !matched {
        return Err(invalid_reply("instance_network_policy"));
    }
    Ok(())
}

pub(crate) async fn launch(
    engine: &Engine,
    journal: &Journal,
    path: &Path,
    options: trail_instance::LaunchOptions,
    cancel: &CancellationToken,
) -> TrailResult<Target> {
    let mut record = journal.record();
    let mut profile = if options.capture_audio { 6_u8 } else { 5_u8 };
    let target = loop {
        let mut args = launch_arguments(path, &record, options);
        if profile >= 1 {
            // These simulated facilities are local to one app and use no host sensors.
            args["synthetic_biometrics"] = true.into();
            args["synthetic_motion"] = true.into();
            args["simulated_clock"] = true.into();
        }
        if profile >= 2 {
            args["inspect_data"] = true.into();
            args["diagnostics"] = true.into();
            if options.loopback_port.is_some() {
                args["capture_network"] = true.into();
            }
        }
        if profile >= 4 {
            args["synthetic_camera"] = true.into();
        }
        if profile >= 5 {
            args["synthetic_microphone"] = true.into();
        }
        if profile >= 6 {
            args["capture_audio"] = true.into();
        }
        let response = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err(cancelled()),
            response = engine.manage(&record.owner,None,"launch",&record.launch,args) => response,
        };
        match response.and_then(|v| Target::read(&v)) {
            Ok(target) => break target,
            Err(error) => {
                LOG.debug("Checking an unconfirmed launch ticket", &[("error.code", LogValue::public(error.code))]);
                let operation = engine.manage(&record.owner, None, "operation", &record.launch, json!({})).await?;
                if let Some(target) = operation_target(&operation)? {
                    break target;
                }
                if profile == 0 || error.detail_value("reason") != Some("instance_request") {
                    return Err(error);
                }
                // A v1 engine can reject optional fields before binding the ticket. Only
                // a proven unbound cancellation/rejection permits a fresh base request.
                let terminal = if operation["state"] == "reserved" {
                    engine.manage(&record.owner, None, "cancel", &record.launch, json!({})).await?
                } else {
                    operation
                };
                if !matches!(terminal["state"].as_str(), Some("canceled" | "rejected"))
                    || operation_target(&terminal)?.is_some()
                {
                    return Err(uncertain());
                }
                let ticket = engine.reserve(&record.owner).await?;
                journal.update(|r| r.launch = ticket.clone())?;
                record.launch = ticket;
                profile -= 1;
            }
        }
    };
    journal.update(|r| r.target = Some(target.clone()))?;
    Ok(target)
}

fn operation_target(value: &Value) -> TrailResult<Option<Target>> {
    match value["state"].as_str() {
        Some("reserved" | "canceled" | "rejected") if value["instance"].is_null() && value["generation"].is_null() => {
            Ok(None)
        }
        Some("queued" | "dispatching" | "complete" | "rejected" | "unknown" | "canceled") => {
            Target::read(value).map(Some)
        }
        _ => Err(uncertain()),
    }
}

/// Resolution of a ticket never resubmits its request. A completed dispatch must identify
/// the exact same generation. A queued action is canceled before inspecting the final state.
pub(crate) async fn resolve_ticket(engine: &Engine, auth: &str, target: &Target, ticket: &str) -> TrailResult<Value> {
    let mut operation = engine.manage(auth, None, "operation", ticket, json!({})).await.map_err(|_| uncertain())?;
    if matches!(operation["state"].as_str(), Some("reserved" | "queued")) {
        operation = engine.manage(auth, None, "cancel", ticket, json!({})).await.map_err(|_| uncertain())?;
    }
    receipt(&operation, target)
}

fn receipt(operation: &Value, target: &Target) -> TrailResult<Value> {
    if !target.matches(operation) {
        return Err(uncertain());
    }
    match operation["state"].as_str() {
        Some("complete") if operation["result"]["value"].is_object() => Ok(operation["result"]["value"].clone()),
        Some("canceled" | "rejected") => {
            Err(TrailError::new(TrailErrorCode::Cancelled, "The engine did not dispatch the operation."))
        }
        _ => Err(uncertain()),
    }
}

#[derive(Clone)]
pub(crate) struct Lease {
    pub engine: Engine,
    pub target: Target,
    pub journal: Journal,
    pub clock: SharedClock,
}

impl Lease {
    pub async fn wait_ready(
        &self,
        options: trail_instance::LaunchOptions,
        cancel: &CancellationToken,
    ) -> TrailResult<bool> {
        let record = self.journal.record();
        let readiness = async {
            loop {
                let status = self.engine.manage(&record.owner, Some(&self.target), "status", "", json!({})).await?;
                record.check_status(&self.target, &status)?;
                if status["stage"] == "running" && status["health"] == "interactive" {
                    check_launch_policy(&status, options)?;
                    // Only management can grant inspection of the app's isolated storage.
                    return Ok(status["inspect_data"] == true);
                }
                if status["stage"] == "exited" || status["cleanup"] == "blocked" {
                    let reason = status["reason"].as_str().unwrap_or_default();
                    return Err(crate::channel::signing_error(reason).unwrap_or_else(|| {
                        TrailError::new(TrailErrorCode::ApplicationNotRunning, "The app exited before it was ready.")
                    }));
                }
                self.clock.sleep_for(PROBE).await;
            }
        };
        // A slow status read while the supervisor prepares the app must not delay a renewal.
        // Keep that read in flight. Never leave a renewal unaccounted for on success.
        tokio::pin!(readiness);
        let deadline = monotonic_deadline(Duration::from_secs(120), self.clock.now());
        loop {
            tokio::select! {
                biased;
                _ = cancel.cancelled() => return Err(cancelled()),
                _ = self.clock.sleep_until(deadline) => return Err(TrailError::new(TrailErrorCode::Timeout, "The app did not become interactive in time.")),
                result = &mut readiness => return result,
                _ = self.clock.sleep_for(RENEW) => self.renew().await?,
            }
        }
    }

    pub async fn read_app_data(&self, operation: &str, args: Value) -> TrailResult<Value> {
        if !matches!(operation, "data_sources" | "data_content" | "data_table") {
            return Err(invalid_reply("app_data_operation"));
        }
        let owner = self.journal.record().owner;
        self.engine.manage(&owner, Some(&self.target), operation, "", args).await
    }

    pub async fn driver(&self) -> TrailResult<String> {
        let driver = self.grant("driver").await?;
        self.journal.update(|record| record.driver = Some(driver.clone()))?;
        Ok(driver)
    }

    async fn grant(&self, role: &str) -> TrailResult<String> {
        let owner = self.journal.record().owner;
        let reply = self.engine.manage(&owner, Some(&self.target), "grant", "", json!({"role":role})).await?;
        reply["auth"].as_str().filter(|s| hex(s, 64)).map(str::to_owned).ok_or_else(|| invalid_reply("grant"))
    }

    pub async fn renew(&self) -> TrailResult<()> {
        let owner = self.journal.record().owner;
        let ticket = self.engine.reserve(&owner).await?;
        self.journal.update(|record| record.renew = Some(ticket.clone()))?;
        let response = self.engine.manage(&owner, Some(&self.target), "renew", &ticket, json!({})).await;
        let renewed = match response {
            Ok(value) => value,
            Err(error) => {
                LOG.debug("Checking a renewal ticket", &[("error.code", LogValue::public(error.code))]);
                resolve_ticket(&self.engine, &owner, &self.target, &ticket).await?
            }
        };
        if renewed["expires_ms"].as_u64().is_none_or(|n| n == 0) {
            return Err(disconnected());
        }
        Ok(())
    }

    pub async fn watch(self, ended: CancellationToken, instance: CancellationToken) {
        while !ended.is_cancelled() {
            tokio::select! {
                _ = self.clock.sleep_for(RENEW) => {}
                _ = ended.cancelled() => return,
            }
            if let Err(error) = self.renew().await {
                LOG.debug("App instance lease ended", &[("error.code", LogValue::public(error.code))]);
                if !ended.is_cancelled() {
                    instance.cancel();
                }
                break;
            }
        }
    }

    async fn reconcile(&self, owner: &str) -> TrailResult<Value> {
        let value = self.engine.manage(owner, Some(&self.target), "reconcile", "", json!({})).await?;
        self.journal.record().check_status(&self.target, &value)?;
        Ok(value)
    }

    /// The supervisor may still hold the generation lock just after its terminal write.
    async fn closed(&self, owner: &str) -> TrailResult<Value> {
        let deadline = monotonic_deadline(Duration::from_secs(15), self.clock.now());
        while self.clock.now() < deadline {
            match self.reconcile(owner).await {
                Ok(value) if quiescent(&value) => return Ok(value),
                Ok(value) if value["cleanup"] == "blocked" => return Err(cleanup_required()),
                Ok(_) => {}
                Err(error) if error.code == TrailErrorCode::ClaimConflict => {
                    LOG.debug("Waiting for instance supervisor", &[("error.code", LogValue::public(error.code))]);
                }
                Err(error) => return Err(error),
            }
            self.clock.sleep_for(PROBE).await;
        }
        Err(cleanup_required())
    }

    pub(super) async fn validate_build(&self, path: &Path) -> TrailResult<()> {
        let record = self.journal.record();
        self.engine.verify().await?;
        let inspection = self.engine.manage(&record.owner, None, "inspect", "", json!({"path":path})).await?;
        let (build, bundle) = inspection_identity(&inspection)?;
        if build != record.build || bundle != record.bundle {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The original app changed. Open the new build as a separate instance.",
            ));
        }
        Ok(())
    }

    /// Stop just this generation, retaining the app home. Record a new intent before
    /// dispatch. Recovery can resolve either side of the transition by the single owner.
    pub(super) async fn relaunch(
        &self,
        path: &Path,
        options: trail_instance::LaunchOptions,
        language: Option<&str>,
        hello: &Value,
        inspect_data: bool,
    ) -> TrailResult<Lease> {
        let record = self.journal.record();
        if self.stop().await?["storage"] != "retained" {
            return Err(cleanup_required());
        }
        let ticket = self.engine.reserve(&record.owner).await?;
        self.journal.update(|current| {
            current.target = None;
            current.launch = ticket.clone();
            current.renew = None;
            current.action = None;
            current.driver = None;
        })?;
        let mut args = launch_arguments(path, &record, options);
        args.as_object_mut().ok_or_else(cleanup_required)?.remove("name");
        if inspect_data {
            args["inspect_data"] = true.into();
        }
        for flag in [
            "synthetic_biometrics",
            "synthetic_motion",
            "simulated_clock",
            "diagnostics",
            "capture_network",
            "synthetic_camera",
            "synthetic_microphone",
            "capture_audio",
        ] {
            if hello[flag] == true {
                args[flag] = true.into();
            }
        }
        if let Some(selection) = language {
            args["language"] = selection.into();
        }
        let response = self.engine.manage(&record.owner, Some(&self.target), "relaunch", &ticket, args).await;
        let target = match response.and_then(|reply| Target::read(&reply)) {
            Ok(target) => target,
            Err(error) => {
                LOG.debug("Resolving an interrupted app relaunch", &[("error.code", LogValue::public(error.code))]);
                let operation = self.engine.manage(&record.owner, None, "operation", &ticket, json!({})).await?;
                operation_target(&operation)?.ok_or(error)?
            }
        };
        if target.instance != self.target.instance || target.generation == self.target.generation {
            return Err(invalid_reply("relaunch_identity"));
        }
        self.journal.update(|current| current.target = Some(target.clone()))?;
        Ok(Lease { target, ..self.clone() })
    }

    async fn stop(&self) -> TrailResult<Value> {
        let record = self.journal.record();
        let status = self.engine.manage(&record.owner, Some(&self.target), "status", "", json!({})).await?;
        record.check_status(&self.target, &status)?;
        if status["stage"] != "exited"
            && let Err(error) = self.engine.manage(&record.owner, Some(&self.target), "stop", "", json!({})).await
        {
            LOG.debug(
                "Confirming instance exit after a lost stop reply",
                &[("error.code", LogValue::public(error.code))],
            );
        }
        self.closed(&record.owner).await
    }

    pub async fn close(&self) -> TrailResult<()> {
        let record = self.journal.record();
        let status = self.stop().await?;
        if status["storage"] == "retained" {
            // A reservation from an interrupted attempt can be canceled, never blindly replayed.
            if let Some((grant, ticket)) = record.dispose {
                let value = self.engine.manage(&grant, None, "cancel", &ticket, json!({})).await?;
                if !matches!(value["state"].as_str(), Some("canceled" | "rejected")) {
                    return Err(cleanup_required());
                }
            }
            let grant = self.grant("dispose").await?;
            let ticket = self.engine.reserve(&grant).await?;
            self.journal.update(|record| record.dispose = Some((grant.clone(), ticket.clone())))?;
            if let Err(error) = self.engine.manage(&grant, Some(&self.target), "dispose", &ticket, json!({})).await {
                LOG.debug("Checking a disposal ticket", &[("error.code", LogValue::public(error.code))]);
                if let Err(error) = resolve_ticket(&self.engine, &grant, &self.target, &ticket).await {
                    LOG.debug("Confirming disposal by reconciliation", &[("error.code", LogValue::public(error.code))]);
                }
            }
        }
        for _ in 0..2 {
            let status = self.closed(&record.owner).await?;
            if status["storage"] != "disposed" {
                return Err(cleanup_required());
            }
        }
        let listed = self.engine.manage(&record.owner, None, "list", "", json!({})).await?;
        if !listed.as_array().is_some_and(Vec::is_empty) {
            return Err(cleanup_required());
        }
        self.journal.remove()
    }
}

fn quiescent(status: &Value) -> bool {
    status.get("held").is_none_or(|held| held == false)
        && status["stage"] == "exited"
        && status["cleanup"] == "complete"
        && status["confirmed_ms"].is_u64()
}

/// Only ask the engine about a ticket and owner recorded in this Trail's private directory.
pub(crate) async fn recover(engine: &Engine, journal: Journal, clock: SharedClock) -> TrailResult<()> {
    let record = journal.record();
    let target = if let Some(target) = record.target {
        target
    } else {
        let query = engine.manage(&record.owner, None, "cancel", &record.launch, json!({})).await;
        let listed = engine.manage(&record.owner, None, "list", "", json!({})).await?;
        let runs = listed.as_array().ok_or_else(cleanup_required)?;
        match runs.as_slice() {
            [run] if run["name"] == record.name && run["build"] == record.build && run["bundle"] == record.bundle => {
                let target = Target::read(run)?;
                if let Ok(operation) = &query
                    && !operation["generation"].is_null()
                    && !target.matches(operation)
                {
                    return Err(cleanup_required());
                }
                if let Err(error) = query {
                    LOG.debug("Found the launch by its private owner", &[("error.code", LogValue::public(error.code))]);
                }
                journal.update(|r| r.target = Some(target.clone()))?;
                target
            }
            [] => {
                let operation = query?;
                if !matches!(operation["state"].as_str(), Some("canceled" | "rejected")) {
                    return Err(cleanup_required());
                }
                return journal.remove();
            }
            _ => return Err(cleanup_required()),
        }
    };
    Lease { engine: engine.clone(), target, journal, clock }.close().await
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn a_lost_reply_requires_a_complete_receipt_for_the_original_generation() {
        let target = Target { instance: "a".repeat(32), generation: "b".repeat(32) };
        let mut status = json!({"instance":target.instance,"generation":target.generation,
            "state":"complete","result":{"value":{"dispatched":true,"sequence":3}}});
        assert_eq!(receipt(&status, &target).unwrap()["sequence"], 3);
        assert!(operation_target(&status).unwrap().is_some_and(|value| value == target));
        for state in ["unknown", "pending", "dispatching", "reserved", "queued", "other"] {
            status["state"] = json!(state);
            assert_eq!(receipt(&status, &target).unwrap_err().code, TrailErrorCode::ActionOutcomeUnknown);
        }
        status["state"] = json!("canceled");
        assert_eq!(receipt(&status, &target).unwrap_err().code, TrailErrorCode::Cancelled);
        status["state"] = json!("complete");
        status["generation"] = json!("c".repeat(32));
        assert_eq!(receipt(&status, &target).unwrap_err().code, TrailErrorCode::ActionOutcomeUnknown);
        assert!(operation_target(&json!({"state":"canceled","instance":null,"generation":null})).unwrap().is_none());
        assert!(operation_target(&json!({"state":"complete"})).is_err());
    }

    #[test]
    fn offline_launch_policy_requires_the_selected_port_and_only_that_port() {
        let options =
            trail_instance::LaunchOptions { loopback_port: std::num::NonZeroU16::new(4010), ..Default::default() };
        let record = Record {
            owner: String::new(),
            launch: String::new(),
            name: "test".into(),
            build: "hash".into(),
            bundle: "com.example.app".into(),
            target: None,
            renew: None,
            driver: None,
            action: None,
            dispose: None,
        };
        let path = Path::new("/Example.app");
        let ordinary = launch_arguments(path, &record, Default::default());
        assert!(ordinary.get("loopback_port").is_none());
        assert!(ordinary.get("capture_audio").is_none());
        let unsolicited = json!({"offline":true, "capture_audio":true});
        assert!(check_launch_policy(&unsolicited, Default::default()).is_err());
        let authorized = trail_instance::LaunchOptions { capture_audio: true, ..Default::default() };
        check_launch_policy(&unsolicited, authorized).unwrap();
        check_launch_policy(&ordinary, Default::default()).unwrap();
        assert!(check_launch_policy(&ordinary, options).is_err());
        let selected = launch_arguments(path, &record, options);
        assert_eq!(selected["offline"], true);
        assert_eq!(selected["loopback_port"], 4010);
        check_launch_policy(&selected, options).unwrap();
        assert!(selected.get("metro_port").is_none());
        let metro = trail_instance::LaunchOptions { metro: true, ..options };
        let mut trusted = selected.clone();
        trusted["metro_port"] = 4010.into();
        check_launch_policy(&trusted, metro).unwrap();
        assert!(check_launch_policy(&trusted, options).is_err());
        trusted["metro_port"] = 4011.into();
        assert!(check_launch_policy(&trusted, metro).is_err());
        assert!(check_launch_policy(&selected, Default::default()).is_err());
        for invalid in [
            json!({"offline":false,"loopback_port":4010}),
            json!({"offline":true,"loopback_port":4011}),
            json!({"offline":true,"loopback_port":"4010"}),
        ] {
            assert!(check_launch_policy(&invalid, options).is_err());
        }
    }

    #[test]
    fn exit_requires_confirmation_cleanup_and_release_by_the_supervisor() {
        let done = json!({"held":false,"stage":"exited","cleanup":"complete","confirmed_ms":900});
        assert!(quiescent(&done));
        for (key, value) in [
            ("held", json!(true)),
            ("stage", json!("running")),
            ("cleanup", json!("blocked")),
            ("confirmed_ms", Value::Null),
        ] {
            let mut other = done.clone();
            other[key] = value;
            assert!(!quiescent(&other), "{key}");
        }
    }
}
