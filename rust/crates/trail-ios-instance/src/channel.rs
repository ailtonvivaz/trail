//! Only the CLI bridges speak to the engine. A control bridge carries one exchange at a
//! time. It is never returned to the pool after cancellation or a framing error.
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufRead, AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::time::timeout;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_instance::{disconnected, invalid_reply, unavailable};

const MAX_LINE: usize = 4 * 1024 * 1024 + 1024;
const MAX_IMAGE: usize = 16 * 1024 * 1024;
const CONTROL_TIMEOUT: Duration = Duration::from_secs(9);
pub(crate) const VERSION: &str = "0.1.1";

pub(crate) fn hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct Target {
    pub instance: String,
    pub generation: String,
}

impl Target {
    pub fn read(value: &Value) -> TrailResult<Self> {
        let target: Self = serde_json::from_value(value.clone()).map_err(|_| invalid_reply("instance_identity"))?;
        if !hex(&target.instance, 32) || !hex(&target.generation, 32) {
            return Err(invalid_reply("instance_identity"));
        }
        Ok(target)
    }

    pub fn matches(&self, value: &Value) -> bool {
        value["instance"] == self.instance && value["generation"] == self.generation
    }
}

#[derive(Clone)]
pub(crate) struct Engine {
    pub binary: PathBuf,
    pub root: PathBuf,
    pub manifest: String,
}

fn installation_error() -> TrailError {
    TrailError::new(TrailErrorCode::CapabilityUnavailable,
        "On Apple silicon, install app-instance using platform setup. For an external package, set TRAIL_APPSIM to the absolute path of a trusted appsim executable and TRAIL_APPSIM_SHA256 to the package manifest digest. Restart the daemon.")
        .detail("reason","ios_instance_engine_unavailable")
}

impl Engine {
    pub async fn verify(&self) -> TrailResult<()> {
        let engine = self.clone();
        tokio::task::spawn_blocking(move || engine.verify_package()).await.map_err(|_| installation_error())?
    }

    pub fn verify_package(&self) -> TrailResult<()> {
        if !self.binary.is_absolute() || !hex(&self.manifest, 64) {
            return Err(installation_error());
        }
        let dir = self.binary.parent().and_then(Path::parent).ok_or_else(installation_error)?;
        if dir.join("bin/appsim") != self.binary {
            return Err(installation_error());
        }
        let read = |path: &Path, limit| {
            let meta = path.symlink_metadata().map_err(|_| installation_error())?;
            if !meta.is_file() || meta.len() > limit {
                return Err(installation_error());
            }
            std::fs::read(path).map_err(|_| installation_error())
        };
        let manifest = read(&dir.join("SHA256SUMS"), 1024 * 1024)?;
        if format!("{:x}", Sha256::digest(&manifest)) != self.manifest {
            return Err(invalid_reply("engine_manifest"));
        }
        // The launcher and native payloads are linked into this executable. The inventory
        // states the release version independently of the live handshake.
        for path in ["bin/appsim", "inventory.json"] {
            let data = read(&dir.join(path), 128 * 1024 * 1024)?;
            let entry = format!("{:x}  {path}", Sha256::digest(&data));
            if !std::str::from_utf8(&manifest).is_ok_and(|s| s.lines().any(|line| line == entry)) {
                return Err(invalid_reply("engine_integrity"));
            }
            if path == "inventory.json"
                && !serde_json::from_slice::<Value>(&data).is_ok_and(|v| v["version"] == VERSION)
            {
                return Err(invalid_reply("engine_version"));
            }
        }
        Ok(())
    }

    pub fn spawn(&self, mode: &str) -> TrailResult<Bridge> {
        let mut command = Command::new(&self.binary);
        command
            .arg(mode)
            .env_clear()
            .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .env("APPSIM_RUST_ROOT", &self.root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        for key in ["HOME", "TMPDIR", "USER", "LANG"] {
            if let Some(value) = std::env::var_os(key) {
                command.env(key, value);
            }
        }
        let mut child = command.spawn().map_err(|_| installation_error())?;
        let input = child.stdin.take().ok_or_else(disconnected)?;
        let output = BufReader::new(child.stdout.take().ok_or_else(disconnected)?);
        Ok(Bridge { child, input, output })
    }

    pub async fn manage(
        &self,
        auth: &str,
        target: Option<&Target>,
        cmd: &str,
        ticket: &str,
        args: Value,
    ) -> TrailResult<Value> {
        let message = request(1, auth, target, cmd, ticket, args);
        let seconds = if matches!(cmd, "inspect" | "launch" | "dispose") { 125 } else { 10 };
        timeout(Duration::from_secs(seconds), async {
            let mut bridge = self.spawn("request")?;
            bridge.send(&message).await?;
            drop(bridge.input);
            let response = receive(&mut bridge.output, &message).await;
            let status = bridge.child.wait().await.map_err(|_| disconnected())?;
            let response = response?;
            if !status.success() || !bridge.output.fill_buf().await.map_err(|_| disconnected())?.is_empty() {
                return Err(invalid_reply("management_exit"));
            }
            Ok(response.value)
        })
        .await
        .map_err(|_| disconnected())?
    }

    pub async fn reserve(&self, auth: &str) -> TrailResult<String> {
        let reply = self.manage(auth, None, "reserve", "", json!({})).await?;
        reply["ticket"]
            .as_str()
            .filter(|ticket| hex(ticket, 32) && reply["ttl_ms"].as_u64().is_some_and(|ms| ms > 0))
            .map(String::from)
            .ok_or_else(|| invalid_reply("reservation"))
    }
}

fn request(v: i32, auth: &str, target: Option<&Target>, cmd: &str, ticket: &str, args: Value) -> Value {
    let mut request = json!({"v":v,"id":uuid::Uuid::new_v4().simple().to_string(),"cmd":cmd,"auth":auth,"args":args});
    if let Some(target) = target {
        request["instance"] = json!(target.instance);
        request["generation"] = json!(target.generation);
    }
    if !ticket.is_empty() {
        request["ticket"] = json!(ticket);
    }
    request
}

pub(crate) struct Bridge {
    pub child: Child,
    pub input: ChildStdin,
    pub output: BufReader<ChildStdout>,
}

impl Bridge {
    async fn send(&mut self, request: &Value) -> TrailResult<()> {
        let mut bytes = serde_json::to_vec(request).map_err(|_| invalid_reply("encoding"))?;
        bytes.push(b'\n');
        if bytes.len() > 65_536 {
            return Err(unavailable("instance_request_too_large"));
        }
        self.input.write_all(&bytes).await.map_err(|_| disconnected())?;
        self.input.flush().await.map_err(|_| disconnected())
    }

    pub async fn control(
        &mut self,
        auth: &str,
        target: &Target,
        cmd: &str,
        ticket: &str,
        args: Value,
    ) -> TrailResult<Reply> {
        let message = request(2, auth, Some(target), cmd, ticket, args);
        timeout(CONTROL_TIMEOUT, async {
            self.send(&message).await?;
            receive(&mut self.output, &message).await
        })
        .await
        .map_err(|_| disconnected())?
    }

    pub async fn finish(mut self) -> TrailResult<()> {
        drop(self.input);
        let status = timeout(Duration::from_secs(3), self.child.wait())
            .await
            .map_err(|_| disconnected())?
            .map_err(|_| disconnected())?;
        if !status.success() {
            return Err(disconnected());
        }
        Ok(())
    }
}

pub(crate) struct Reply {
    pub value: Value,
    pub png: Vec<u8>,
}

async fn line(reader: &mut (impl AsyncBufRead + Unpin)) -> TrailResult<Value> {
    let mut data = Vec::new();
    loop {
        let buffer = reader.fill_buf().await.map_err(|_| disconnected())?;
        if buffer.is_empty() {
            return Err(disconnected());
        }
        let end = buffer.iter().position(|&b| b == b'\n');
        let count = end.unwrap_or(buffer.len());
        if data.len() + count > MAX_LINE {
            return Err(invalid_reply("oversize_reply"));
        }
        data.extend_from_slice(&buffer[..count]);
        reader.consume(count + usize::from(end.is_some()));
        if end.is_some() {
            break;
        }
    }
    serde_json::from_slice(&data).map_err(|_| invalid_reply("malformed_reply"))
}

async fn receive(reader: &mut (impl AsyncBufRead + Unpin), request: &Value) -> TrailResult<Reply> {
    let mut encoded = String::new();
    let mut count = 0;
    loop {
        let mut value = line(reader).await?;
        if ["v", "id", "instance", "generation", "ticket"].iter().any(|key| request.get(key) != value.get(key)) {
            return Err(invalid_reply("reply_binding"));
        }
        if ["chunk", "ok", "error"].iter().filter(|key| value.get(**key).is_some()).count() != 1 {
            return Err(invalid_reply("reply_shape"));
        }
        if let Some(error) = value.get("error") {
            return Err(command_error(request["cmd"].as_str().unwrap_or_default(), error.as_str().unwrap_or_default()));
        }
        if let Some(data) = value.get("chunk") {
            let chunk = data.as_str().ok_or_else(|| invalid_reply("capture_chunk"))?;
            if request["cmd"] != "shot"
                || value["index"].as_u64() != Some(count)
                || count >= 342
                || chunk.is_empty()
                || chunk.len() > 65_536
                || encoded.len() + chunk.len() > MAX_IMAGE.div_ceil(3) * 4
            {
                return Err(invalid_reply("capture_chunk"));
            }
            encoded.push_str(chunk);
            count += 1;
            continue;
        }
        let value = value["ok"].take();
        let mut png = Vec::new();
        if request["cmd"] == "shot" {
            png = STANDARD.decode(&encoded).map_err(|_| invalid_reply("capture_encoding"))?;
            if png.is_empty()
                || png.len() > MAX_IMAGE
                || value["length"].as_u64() != Some(png.len() as u64)
                || value["sha256"] != format!("{:x}", Sha256::digest(&png))
            {
                return Err(invalid_reply("capture_integrity"));
            }
        }
        return Ok(Reply { value, png });
    }
}

/// Whitelist machine codes. The app's text and the management payload are never log values.
pub(super) fn signing_error(reason: &str) -> Option<TrailError> {
    use TrailErrorCode as Code;
    let (code, message) = match reason {
        "signing_timeout" => (Code::Timeout, "Signing or verifying the app took too long."),
        "signing_failed" => (Code::ApplicationNotRunning, "The app could not be signed or verified."),
        _ => return None,
    };
    Some(TrailError::new(code, message).detail("reason", reason))
}

/// Why an app ended before it was ready. The engine stops an app whose interface does not answer in
/// time while it opens, which a busy Mac can cause: that is not the app exiting by itself.
pub(super) fn launch_error(reason: &str) -> TrailError {
    if let Some(error) = signing_error(reason) {
        return error;
    }
    match reason {
        "agent_timeout" | "launch_timeout" => TrailError::new(
            TrailErrorCode::Timeout,
            "The app didn't respond while it was opening. Try again when the Mac is less busy.",
        )
        .detail("reason", "instance_launch_timeout"),
        _ => TrailError::new(TrailErrorCode::ApplicationNotRunning, "The app exited before it was ready."),
    }
}

fn command_error(command: &str, code: &str) -> TrailError {
    if command == "shake" && code == "no_focus" {
        return TrailError::new(
            TrailErrorCode::TargetNotActionable,
            "The app has no first responder for a shake event.",
        )
        .detail("reason", "instance_shake_focus");
    }
    engine_error(code)
}

fn engine_error(code: &str) -> TrailError {
    if let Some(error) = signing_error(code) {
        return error;
    }
    use TrailErrorCode as Code;
    let (kind, reason, message) = match code {
        "busy" => (Code::ClaimConflict, "engine_busy", "The app instance engine is busy."),
        "stale_generation" | "expired" | "denied" => {
            (Code::SessionStale, "instance_authority", "The instance generation or grant is no longer valid.")
        }
        "no_focus" => (Code::TargetNotActionable, "instance_no_focus", "Focus an editable field before typing."),
        "stale_geometry" | "stale_target" => {
            (Code::TargetNotActionable, "instance_target_changed", "The screen changed. Read it again.")
        }
        "invalid_build" | "unsupported_build" | "unsupported_architecture" | "incompatible_build" => {
            (Code::InvalidArgument, "instance_build", "Use an arm64 iOS Simulator app build.")
        }
        "build_changed" => (
            Code::InvalidArgument,
            "instance_build_changed",
            "The app build changed while opening. Select the build again.",
        ),
        "unsupported" | "unknown_command" => return unavailable("instance_command"),
        "deadline" | "outcome_unknown" => return trail_instance::uncertain(),
        "cleanup_blocked" | "unsafe_storage" => return trail_instance::cleanup_required(),
        "invalid_request" => (Code::InvalidArgument, "instance_request", "The engine did not accept these options."),
        "conflict" => (Code::TargetNotActionable, "instance_conflict", "The app is busy. Check its current state."),
        "oversize" => (Code::InvalidArgument, "instance_limit", "The request exceeds the engine's limit."),
        "incompatible_version" => return invalid_reply("engine_protocol"),
        "no_surface" => (Code::DeviceNotReady, "instance_surface", "The app has no visible surface yet."),
        _ => (
            Code::RunnerUnavailable,
            "instance_engine_failure",
            "The app instance engine could not complete the request.",
        ),
    };
    TrailError::new(kind, message).detail("reason", reason)
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    #[test]
    fn a_shake_without_a_responder_never_suggests_typing() {
        assert_eq!(command_error("shake", "no_focus").detail_value("reason"), Some("instance_shake_focus"));
        assert_eq!(command_error("fill", "no_focus").detail_value("reason"), Some("instance_no_focus"));
    }

    #[test]
    fn malformed_and_replaced_builds_are_input_errors() {
        for code in ["invalid_build", "build_changed"] {
            assert_eq!(engine_error(code).code, TrailErrorCode::InvalidArgument);
        }
        assert_eq!(engine_error("io_failed").code, TrailErrorCode::RunnerUnavailable);
    }

    #[test]
    fn launch_errors_keep_only_known_signing_reasons() {
        for (reason, code) in
            [("signing_timeout", TrailErrorCode::Timeout), ("signing_failed", TrailErrorCode::ApplicationNotRunning)]
        {
            let direct = engine_error(reason);
            assert_eq!(direct.code, code);
            assert_eq!(direct.detail_value("reason"), Some(reason));
            let staged = signing_error(reason).unwrap();
            assert_eq!(staged.code, direct.code);
            assert_eq!(staged.detail_value("reason"), direct.detail_value("reason"));
        }
        assert!(signing_error("private app text").is_none());
        assert_eq!(launch_error("signing_timeout"), signing_error("signing_timeout").unwrap());
        for reason in ["agent_timeout", "launch_timeout"] {
            let error = launch_error(reason);
            assert_eq!(
                (error.code, error.detail_value("reason")),
                (TrailErrorCode::Timeout, Some("instance_launch_timeout"))
            );
        }
        assert_eq!(
            launch_error("private app text"),
            TrailError::new(TrailErrorCode::ApplicationNotRunning, "The app exited before it was ready.")
        );
    }

    fn reply(request: &Value) -> Value {
        json!({"id":request["id"],"v":request["v"],"ok":{}})
    }

    #[tokio::test]
    async fn rejects_an_unbound_downgraded_or_interrupted_reply() {
        let query = request(1, "", None, "reserve", "", json!({}));
        let valid = reply(&query);
        assert!(receive(&mut format!("{valid}\n").as_bytes(), &query).await.is_ok());
        for field in ["id", "v", "ticket", "generation", "instance", "error"] {
            let mut invalid = valid.clone();
            invalid[field] = json!(0);
            let data = format!("{invalid}\n");
            assert!(
                matches!(receive(&mut data.as_bytes(), &query).await, Err(err) if err.code==TrailErrorCode::RunnerIncompatible),
                "{field}"
            );
        }
        let data = format!("{valid}");
        assert!(
            matches!(receive(&mut data.as_bytes(), &query).await, Err(err) if err.code==TrailErrorCode::SessionStale)
        );
    }

    #[tokio::test]
    async fn requires_ordered_chunks_and_the_digest_of_the_whole_image() {
        let query = request(2, "", None, "shot", "", json!({}));
        let mut chunk = reply(&query);
        chunk.as_object_mut().unwrap().remove("ok");
        chunk["chunk"] = json!(STANDARD.encode(b"sample"));
        chunk["index"] = json!(0);
        let mut end = reply(&query);
        end["ok"] = json!({"length":6,"sha256":format!("{:x}",Sha256::digest(b"sample"))});
        let valid = format!("{chunk}\n{end}\n");
        let image = receive(&mut valid.as_bytes(), &query).await.unwrap();
        assert_eq!(image.png, b"sample");
        let duplicate = format!("{chunk}\n{chunk}\n{end}\n");
        assert!(receive(&mut duplicate.as_bytes(), &query).await.is_err());
        end["ok"]["sha256"] = json!("a".repeat(64));
        let corrupt = format!("{chunk}\n{end}\n");
        assert!(receive(&mut corrupt.as_bytes(), &query).await.is_err());
    }

    #[test]
    fn package_identity_is_bound_to_the_pinned_manifest() {
        let home = tempfile::tempdir().unwrap();
        let folder = home.path();
        std::fs::create_dir(folder.join("bin")).unwrap();
        let binary = folder.join("bin/appsim");
        let inventory = json!({"version":VERSION}).to_string();
        std::fs::write(&binary, b"test").unwrap();
        std::fs::write(folder.join("inventory.json"), &inventory).unwrap();
        let manifest =
            format!("{:x}  bin/appsim\n{:x}  inventory.json\n", Sha256::digest(b"test"), Sha256::digest(inventory));
        std::fs::write(folder.join("SHA256SUMS"), &manifest).unwrap();
        let engine = Engine {
            binary: binary.clone(),
            root: folder.join("root"),
            manifest: format!("{:x}", Sha256::digest(&manifest)),
        };
        engine.verify_package().unwrap();
        std::fs::write(binary, b"replaced").unwrap();
        assert_eq!(engine.verify_package().unwrap_err().code, TrailErrorCode::RunnerIncompatible);
    }
}
