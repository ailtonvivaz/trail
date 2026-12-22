use std::sync::Arc;

use trail_network::NetworkSharingService;

use super::DaemonApplication;

impl DaemonApplication {
    /// Network sharing: the composition calls `restore` once the daemon is ready and
    /// `stop_listening` when it shuts down.
    pub fn network_sharing(&self) -> &Arc<NetworkSharingService> {
        &self.network_sharing
    }
}
