//! The Local Network permission: the access state and the one path watch.

use std::sync::Arc;

use trail_base::OwnedTask;

use super::connection::Phase;
use super::{Inner, IosLocalNetworkAccess, LOG, State};
use crate::local_network_path_watch::IosLocalNetworkPathVerdict;
use crate::locked;

impl Inner {
    /// Sets the access state; true when it changed (and the owner was told).
    pub(super) fn set_access(&self, state: &State, new: IosLocalNetworkAccess) -> bool {
        let changed = std::mem::replace(&mut *locked(&self.access), new) != new;
        if changed && let Some(on_change) = &state.on_access_change {
            on_change();
        }
        changed
    }

    /// Opens the one path watch unless one runs. The denial is the process's, so it answers for every
    /// phone.
    pub(super) fn start_path_watch(self: &Arc<Self>, state: &mut State) {
        if !state.running || state.path_watch.is_some() {
            return;
        }
        LOG.debug("watching the Local Network path", &[]);
        let mut verdicts = self.dependencies.path_watcher.watch();
        state.path_watches += 1;
        let watch = state.path_watches;
        let weak = Arc::downgrade(self);
        let task = OwnedTask::spawn(async move {
            while let Some(verdict) = verdicts.next().await {
                let Some(inner) = weak.upgrade() else { break };
                inner.path_verdict(watch, verdict);
            }
        });
        state.path_watch = Some((watch, task));
    }

    fn path_verdict(self: &Arc<Self>, watch: u64, verdict: IosLocalNetworkPathVerdict) {
        let mut state = self.state();
        if !state.running || state.path_watch.as_ref().is_none_or(|(current, _)| *current != watch) {
            return;
        }
        match verdict {
            IosLocalNetworkPathVerdict::Denied => {
                state.path_denied = true;
                if self.set_access(&state, IosLocalNetworkAccess::Denied) {
                    LOG.notice("Local Network access denied: iPhones on Wi-Fi cannot be reached", &[]);
                }
                // No retry loop against a permission that has to be granted: the grant itself wakes
                // them.
                for device in state.devices.values_mut().filter(|device| device.phase == Phase::Waiting) {
                    device.retry = None;
                }
            }
            IosLocalNetworkPathVerdict::Allowed => {
                // Only a grant after the watch itself saw the denial counts: a first `allowed` while
                // the browser is still denied would restart a browser that is denied again (a loop);
                // keep watching instead.
                if !state.path_denied && state.browser_denied {
                    LOG.debug("Local Network path usable while the browser is denied; still watching", &[]);
                    return;
                }
                let was_denied = state.path_denied;
                let restarts_browser = state.browser_denied;
                state.path_denied = false;
                state.browser_denied = false;
                state.path_watch = None;
                // Allowed without a denial seen: the failure was something else; the normal backoff
                // goes on.
                if !was_denied {
                    return;
                }
                LOG.notice("Local Network access allowed again; reconnecting the waiting iPhones", &[]);
                self.set_access(&state, IosLocalNetworkAccess::Available);
                // Dropping the watch cancelled the task this runs in: the reconnect gets a task of
                // its own.
                let weak = Arc::downgrade(self);
                tokio::spawn(async move {
                    if let Some(inner) = weak.upgrade() {
                        inner.resume_after_grant(restarts_browser).await;
                    }
                });
            }
        }
    }

    async fn resume_after_grant(self: &Arc<Self>, restarts_browser: bool) {
        if !self.state().running {
            return;
        }
        self.reconnect_waiting().await;
        let mut state = self.state();
        if restarts_browser && state.running {
            self.dependencies.browser.stop();
            state.browsing = None;
            self.start_browsing(&mut state);
        }
    }
}
