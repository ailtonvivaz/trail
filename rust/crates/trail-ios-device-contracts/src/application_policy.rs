use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use futures_util::FutureExt;
use futures_util::future::BoxFuture;
use trail_base::TrailResult;
use trail_runtime::ConfirmationRequest;

/// The rules the application provider needs the Session layer for. The provider is mechanism plus
/// these questions; who the app under test is and how a person confirms live above the connection
/// (the Session owns both), so they come in as closures.
#[derive(Clone)]
pub struct IosDeviceApplicationPolicy {
    /// Whether the bundle identifier is the app under test (the Session's selected application).
    /// Trail only terminates, uninstalls and resets that app, and the ones it installed itself in
    /// this daemon run.
    pub is_under_test: Arc<dyn Fn(String) -> BoxFuture<'static, bool> + Send + Sync>,
    /// Returns when the person confirmed the request (this Session, or on this call), fails with
    /// `confirmation_required` otherwise. Nothing has run when it fails.
    pub confirm: Arc<dyn Fn(ConfirmationRequest) -> BoxFuture<'static, TrailResult<()>> + Send + Sync>,
    /// Called just before Trail ends a process on purpose, so the crash watcher does not read the
    /// exit as a crash.
    pub will_terminate: Arc<dyn Fn(String) -> BoxFuture<'static, ()> + Send + Sync>,
}

impl IosDeviceApplicationPolicy {
    /// No app is under test and nothing is confirmable: the destructive operations refuse or ask.
    /// The default until the Session layer wires the real ones, so a missing wiring can never act on
    /// a device.
    pub fn fail_closed() -> Self {
        Self {
            is_under_test: Arc::new(|_: String| async { false }.boxed()),
            confirm: Arc::new(|request: ConfirmationRequest| {
                async move { Err::<(), _>(request.required_error()) }.boxed()
            }),
            will_terminate: Arc::new(|_: String| async {}.boxed()),
        }
    }
}

/// An artifact Trail installed.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosDeviceInstalledArtifactEntry {
    pub url: PathBuf,
    /// SHA-256 of an `.ipa`; `None` for an `.app` folder (path only).
    pub sha256: Option<String>,
}

/// What Trail remembers of the apps it installed in this daemon run: the artifact, for a reset, and
/// the fact that the app is Trail's to manage. In memory only: after a daemon restart a reset finds
/// no artifact and says `requires_local_artifact`.
#[derive(Default)]
pub struct IosDeviceInstalledArtifactBook {
    entries: Mutex<HashMap<String, IosDeviceInstalledArtifactEntry>>,
}

impl IosDeviceInstalledArtifactBook {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn remember(&self, bundle_identifier: &str, url: PathBuf, sha256: Option<String>) {
        self.lock().insert(bundle_identifier.to_owned(), IosDeviceInstalledArtifactEntry { url, sha256 });
    }

    pub fn entry(&self, bundle_identifier: &str) -> Option<IosDeviceInstalledArtifactEntry> {
        self.lock().get(bundle_identifier).cloned()
    }

    pub fn forget(&self, bundle_identifier: &str) {
        self.lock().remove(bundle_identifier);
    }

    pub fn contains(&self, bundle_identifier: &str) -> bool {
        self.lock().contains_key(bundle_identifier)
    }

    fn lock(&self) -> MutexGuard<'_, HashMap<String, IosDeviceInstalledArtifactEntry>> {
        self.entries.lock().unwrap_or_else(PoisonError::into_inner)
    }
}
