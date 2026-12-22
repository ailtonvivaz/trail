//! What a person sends to support, and how Trail learns that a newer release exists.
//!
//! [`DiagnosticsExporter`] writes one `.zip` about a problem on this machine; in a release build it
//! carries only Trail. [`check_for_update`] reads the release feed, and
//! [`TrailUpdateRequestToken`] is what lets the command line ask the app to install.

#![forbid(unsafe_code)]

mod diagnostics_commands;
mod diagnostics_exporter;
mod diagnostics_fact;
mod diagnostics_host_facts;
mod diagnostics_release_archive;
mod json_text;
mod trail_update_feed;
mod trail_update_request_token;

pub use diagnostics_commands::{CommandOutcome, DiagnosticsCommands, HostCommands, write_zip_archive};
pub use diagnostics_exporter::{
    DiagnosticsDaemon, DiagnosticsEnvironment, DiagnosticsExport, DiagnosticsExporter, DiagnosticsSection,
    DiagnosticsSectionStatus, diagnostics_archive_name,
};
pub use trail_update_feed::{
    DEFAULT_FEED_TIMEOUT, DEFAULT_FEED_URL, FEED_URL_ENVIRONMENT_KEY, SystemRelease, TrailUpdateFeedError,
    TrailUpdateItem, TrailUpdateStatus, check_for_update, feed_url, fetch_feed, newest_item, update_status,
};
pub use trail_update_request_token::{
    TOKEN_FILE_NAME, TOKEN_LENGTH, TOKEN_MAXIMUM_AGE, TrailUpdateRequestToken, is_well_formed_token,
};
