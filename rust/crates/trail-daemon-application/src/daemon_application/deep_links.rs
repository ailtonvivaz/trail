//! Deep Links saved per application.

use trail_application::SavedDeepLinkCollection;
use trail_base::{EventStream, OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_daemon_services::DaemonDeepLinkStoreError;

use super::DaemonApplication;

/// A broken contract answers with its own error; a failure of the store itself is not the client's.
fn public_error(error: DaemonDeepLinkStoreError, operation: &str) -> TrailError {
    match error {
        DaemonDeepLinkStoreError::Contract(error) => error,
        _ => TrailError::new(TrailErrorCode::Internal, format!("The daemon could not {operation}."))
            .cause(TrailErrorCode::Internal),
    }
}

impl DaemonApplication {
    /// A signal after each Deep Link saved or deleted through this daemon for `application_id`.
    pub fn deep_link_changes(&self, application_id: &str) -> EventStream<()> {
        self.deep_links_signal.changes(Some(application_id.to_owned()))
    }

    fn told_of_deep_links(&self, application_id: &str) -> OnDrop<impl FnOnce() + use<>> {
        let (signal, application_id) = (self.deep_links_signal.clone(), application_id.to_owned());
        OnDrop::new(move || signal.notify(&application_id))
    }

    pub fn saved_deep_links(&self, application_id: &str) -> TrailResult<SavedDeepLinkCollection> {
        self.require_admission()?;
        self.deep_links.list(application_id).map_err(|error| public_error(error, "list saved Deep Links"))
    }

    pub fn save_deep_link(
        &self,
        application_id: &str,
        name: Option<&str>,
        url: &str,
    ) -> TrailResult<SavedDeepLinkCollection> {
        self.require_admission()?;
        let _told = self.told_of_deep_links(application_id);
        self.deep_links
            .save(application_id, url, name)
            .and_then(|_| self.deep_links.list(application_id))
            .map_err(|error| public_error(error, "save Deep Link"))
    }

    pub fn delete_saved_deep_link(&self, application_id: &str, link_id: &str) -> TrailResult<bool> {
        self.require_admission()?;
        let _told = self.told_of_deep_links(application_id);
        self.deep_links.delete(application_id, link_id).map_err(|error| public_error(error, "delete saved Deep Link"))
    }
}
