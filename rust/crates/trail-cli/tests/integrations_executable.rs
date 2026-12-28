//! How an agent's configuration reads back against the stable path `trail integrations connect`
//! writes, with every file in a temporary folder.

#![cfg(unix)]

use std::collections::HashMap;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::PathBuf;

use trail_client::installation::{TrailCommandLink, TrailStableExecutable};
use trail_mcp::agent_integration::{self, RegistrationState, TrailAgent};

struct Sandbox {
    root: PathBuf,
}

impl Sandbox {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!("trail-integrations-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&root).unwrap();
        Self { root: root.canonicalize().unwrap() }
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.root) {
            eprintln!("The temporary folder was not removed: {error}");
        }
    }
}

#[test]
fn an_agent_configuration_reads_registered_through_the_link_the_physical_path_or_another_trail() {
    let sandbox = Sandbox::new();
    let physical = sandbox.root.join("libexec/trail/trail");
    let link_directory = sandbox.root.join("managed");
    let managed_link = link_directory.join("trail");
    let home = sandbox.root.join("home");
    for directory in [physical.parent().unwrap(), link_directory.as_path(), home.as_path()] {
        std::fs::create_dir_all(directory).unwrap();
    }
    std::fs::write(&physical, "#!/bin/sh\n").unwrap();
    std::fs::set_permissions(&physical, std::fs::Permissions::from_mode(0o755)).unwrap();
    symlink(&physical, &managed_link).unwrap();
    let another = sandbox.root.join("another/trail");
    std::fs::create_dir_all(another.parent().unwrap()).unwrap();
    std::fs::write(&another, "").unwrap();

    let variables = HashMap::from([(
        TrailCommandLink::DIRECTORY_ENVIRONMENT_KEY.to_owned(),
        link_directory.to_string_lossy().into_owned(),
    )]);
    let link = TrailCommandLink::new(&home, variables, true, Some(&physical));
    let stable = TrailStableExecutable::resolve(&link, Some(&physical), Some(&physical)).path;
    assert_eq!(stable, managed_link.to_string_lossy());

    let state = |registered: &std::path::Path| {
        let configuration = serde_json::json!({
            "mcpServers": { "trail": { "command": registered.to_string_lossy(), "args": ["mcp"] } },
        });
        std::fs::write(home.join(".claude.json"), serde_json::to_vec(&configuration).unwrap()).unwrap();
        let (state, written) = agent_integration::status(TrailAgent::ClaudeCode, &home, &HashMap::new(), &stable);
        assert_eq!(written.as_deref(), registered.to_str());
        state
    };
    assert_eq!(state(&managed_link), RegistrationState::Registered);
    assert_eq!(state(&physical), RegistrationState::Registered);
    assert_eq!(state(&another), RegistrationState::RegisteredElsewhere(another.to_string_lossy().into_owned()));
}
