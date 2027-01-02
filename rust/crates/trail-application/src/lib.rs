//! The applications of a device: what is installed, icons, saved deep links, and the Session's
//! view of which application is in front.

#![forbid(unsafe_code)]

mod application;
mod application_context;
mod dates;
mod notifications;
pub use notifications::{NotificationOperation, PushContent, PushFields, PushMessage};
mod text;

pub use application::application_connection::ApplicationConnection;
pub use application::application_export_destination::ApplicationExportDestination;
pub use application::application_icon::{
    ApplicationIcon, ApplicationIconAvailability, ApplicationIconCache, ApplicationIconCacheKey,
    ApplicationIconDescriptor, ApplicationIconLimits, ApplicationIconUnavailableReason,
};
pub use application::application_models::{
    ApplicationBuildType, ApplicationDataAccess, ApplicationDetails, ApplicationDistribution, ApplicationExport,
    ApplicationLaunchOptions, ApplicationList, ApplicationOperation, ApplicationOperationReceipt, InstalledApplication,
};
pub use application::saved_deep_link::{
    SavedDeepLink, SavedDeepLinkCollection, SavedDeepLinkContract, SavedDeepLinkLimits, absolute_url_string,
    url_string_with_scheme,
};
pub use application_context::application_context::{
    ApplicationContextConnection, ApplicationContextHealth, ApplicationContextHeartbeat, ApplicationContextMetrics,
    ApplicationContextObservationStream, ApplicationContextSnapshot, ApplicationSurfaceDiagnostics,
    SessionApplicationContext,
};
pub use application_context::application_context_demand::ApplicationContextDemand;
pub use application_context::application_context_snapshot_stream::ApplicationContextSnapshotStream;
