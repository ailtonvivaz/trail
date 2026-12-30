//! Installs the Android SDK pieces and creates an AVD without Java or Android Studio.
//!
//! - [`manifest`]: Google's repository XMLs and their cached copies.
//! - [`downloader`]: resumable, checksum-verified downloads, and the HTTP client.
//! - [`installer`]: unpacks a package and swaps it into the SDK.
//! - [`license_store`]: the SDK license acceptance files.
//! - [`detector`]: what is still missing, as a platform setup entry and plan.
//! - [`provider`]: the platform setup provider that runs the plan's steps.
//! - [`avd_writer`]: writes an AVD and fetches its device-art skin.

mod api_level;
mod archive;
mod avd_writer;
mod commands;
mod detector;
mod device_models;
mod disk;
mod downloader;
mod files;
mod host_adb;
mod host_files;
mod installer;
mod license_store;
mod manifest;
mod provider;
mod watcher;
pub use watcher::watch_names;

pub use api_level::ImageVersion;
pub use archive::{ArchiveExtractor, ExtractError, ZipExtractor};
pub use avd_writer::{
    AndroidAVDSpec, AndroidAVDWriteError, AndroidAVDWriter, AndroidSkinFetcher, HttpSkinSource, SkinSource,
    default_avd_home,
};
pub use commands::HostCommands;
pub use detector::{
    AdbPresenceSource, AndroidAdbPresence, AndroidAddDevice, AndroidSetupComponent, AndroidSetupDetector,
    FreeDiskSource, ManifestSource, RunningEmulatorSource, SdkRootSource,
};
pub use device_models::{AndroidDeviceModel, AndroidDeviceModels};
pub use disk::system_free_disk_bytes;
pub use downloader::{
    AndroidPackageDownloadError, AndroidPackageDownloader, DownloadProgress, PackageBody, PackageDownload,
    PackageHttpTransport, PackageRequest, PackageResponse, ReqwestTransport,
};
pub use host_adb::{AndroidLooseAdbHealth, host_adb_presence, host_adb_watch_folders};
pub use installer::{
    AndroidPackageInstallError, AndroidPackageInstaller, AndroidSourceDependency, AndroidSourceProperties,
};
pub use license_store::{AndroidLicenseError, AndroidLicenseStore};
pub use manifest::{
    AndroidRepositoryArchive, AndroidRepositoryDependency, AndroidRepositoryHost, AndroidRepositoryManifest,
    AndroidRepositoryManifestCache, AndroidRepositoryManifestError, AndroidRepositoryPackage,
    AndroidRepositoryRevision, AndroidRepositorySource, RepositoryFetch, RepositoryResponse, WallClock,
    system_wall_clock,
};
pub use provider::{AndroidPlatformSetupProvider, AndroidSetupParts, WatchFoldersSource};
