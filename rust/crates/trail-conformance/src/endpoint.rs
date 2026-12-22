//! Finding a running daemon the way any client does: through its data folder.

use serde_json::Value;
use std::path::Path;

#[derive(Debug, Clone)]
pub struct Endpoint {
    pub port: u16,
    pub token: String,
    pub process_id: u32,
}

impl Endpoint {
    /// Reads the registry and the credential in `home` (a `TRAIL_HOME`).
    pub fn in_home(home: &Path) -> Result<Self, String> {
        let runtime = home.join("runtime");
        let bytes = std::fs::read(runtime.join("registry-v1.json")).map_err(|error| format!("registry: {error}"))?;
        let registry: Value = serde_json::from_slice(&bytes).map_err(|error| format!("registry: {error}"))?;
        let text = |key: &str| registry[key].as_str().ok_or_else(|| format!("registry: no {key}"));
        let port =
            text("canonicalHost")?.rsplit(':').next().and_then(|port| port.parse().ok()).ok_or("registry: port")?;
        let token = std::fs::read_to_string(runtime.join(text("tokenRelativePath")?))
            .map_err(|error| format!("token: {error}"))?;
        let process_id = registry["pid"].as_u64().and_then(|pid| u32::try_from(pid).ok()).ok_or("registry: pid")?;
        Ok(Self { port, token, process_id })
    }

    pub fn host(&self) -> String {
        format!("127.0.0.1:{}", self.port)
    }
}
