//! The host-side check before an install uploads any byte: the build is not for the simulator, its
//! profile has not expired and covers the device's UDID. Trail never signs; a refusal here only
//! spares a failed upload.

use std::fs;
use std::io::Read;
use std::path::Path;
use std::time::SystemTime;

use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic, SafeDiagnostic};
use trail_ios_device_link::{ProfileExpiryPolicy, ProvisioningProfile, ProvisioningProfileDecoder};
use trail_logging::{Area, LogValue, Logger};

use trail_application::ApplicationDistribution;

use crate::mach_o_platform::MachOPlatform;
use crate::property_list::{parse_dictionary, string, strings};

static LOG: Logger = Logger::new(Area::Ios, "device-provisioning-artifact");

/// What the precheck needs from the artifact, already read, so the decision is a pure function.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ProvisioningArtifact {
    /// `None` when the artifact carries no `embedded.mobileprovision`.
    pub profile_data: Option<Vec<u8>>,
    /// The first bytes of the main executable (load commands), for the simulator check.
    pub executable_header: Option<Vec<u8>>,
    /// `CFBundleSupportedPlatforms` from `Info.plist`, used when the header is unavailable.
    pub supported_platforms: Vec<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ProvisioningPrecheckResult {
    /// Safe to upload. `profile` is `None` for an artifact without an embedded profile (the device
    /// decides); `warning` is a `profile_expiring` diagnostic when the profile is close to the end.
    Allowed {
        profile: Option<ProvisioningProfile>,
        warning: Option<SafeDiagnostic>,
    },
    Refused(SafeDiagnostic),
}

impl ProvisioningPrecheckResult {
    pub fn diagnostic(&self) -> Option<&SafeDiagnostic> {
        match self {
            Self::Allowed { warning, .. } => warning.as_ref(),
            Self::Refused(diagnostic) => Some(diagnostic),
        }
    }

    fn silent() -> Self {
        Self::Allowed { profile: None, warning: None }
    }
}

#[derive(Debug, Clone, Default)]
pub struct ProvisioningPrecheck {
    pub expiry_policy: ProfileExpiryPolicy,
}

impl ProvisioningPrecheck {
    pub fn new(expiry_policy: ProfileExpiryPolicy) -> Self {
        Self { expiry_policy }
    }

    pub fn evaluate(
        &self,
        artifact: &ProvisioningArtifact,
        device_udid: &str,
        now: SystemTime,
    ) -> ProvisioningPrecheckResult {
        if is_simulator_build(artifact) {
            return ProvisioningPrecheckResult::Refused(PhysicalDeviceDiagnostic::SimulatorBuild.diagnostic());
        }
        // App Store style artifacts carry no profile; the device's `installd` is the authority.
        let Some(profile_data) = &artifact.profile_data else { return ProvisioningPrecheckResult::silent() };
        let profile = match ProvisioningProfileDecoder::decode(profile_data) {
            Ok(profile) => profile,
            Err(error) => {
                // An unreadable profile is not proof of a bad build: the device decides.
                LOG.debug("embedded profile not decoded", &[("error", LogValue::error(&error))]);
                return ProvisioningPrecheckResult::silent();
            }
        };
        let profile_fields = vec![DiagnosticField::new("profileName", profile.name.clone())];
        if profile.has_expired(now) {
            return ProvisioningPrecheckResult::Refused(
                self.expiry_policy
                    .diagnostic(&profile, now)
                    .unwrap_or_else(|| PhysicalDeviceDiagnostic::ProfileExpired.diagnostic_with_fields(profile_fields)),
            );
        }
        // No device list and no `ProvisionsAllDevices` is an App Store profile: `installd` refuses
        // it on every device (0xe8008015), only the App Store or TestFlight installs that build.
        if profile.distribution() == ApplicationDistribution::Store {
            return ProvisioningPrecheckResult::Refused(
                PhysicalDeviceDiagnostic::StoreBuild.diagnostic_with_fields(profile_fields),
            );
        }
        if !profile.covers(device_udid) {
            return ProvisioningPrecheckResult::Refused(
                PhysicalDeviceDiagnostic::SignatureInvalidForUdid.diagnostic_with_fields(profile_fields),
            );
        }
        let warning = self.expiry_policy.diagnostic(&profile, now);
        ProvisioningPrecheckResult::Allowed { profile: Some(profile), warning }
    }
}

fn is_simulator_build(artifact: &ProvisioningArtifact) -> bool {
    if let Some(header) = &artifact.executable_header
        && !MachOPlatform::platforms(header).is_empty()
    {
        return MachOPlatform::is_simulator_only(header);
    }
    let supports = |name: &str| artifact.supported_platforms.iter().any(|platform| platform == name);
    supports("iPhoneSimulator") && !supports("iPhoneOS")
}

/// Enough for the header and every load command of an arm64 executable.
pub(crate) const HEADER_BYTE_LIMIT: u64 = 64 * 1024;

/// Reads a `.app` bundle folder into a `ProvisioningArtifact`, with no subprocess.
pub struct ProvisioningArtifactReader;

impl ProvisioningArtifactReader {
    pub fn read(app_bundle: &Path) -> ProvisioningArtifact {
        let profile_data = optional_file(&app_bundle.join("embedded.mobileprovision"));
        let mut supported_platforms = Vec::new();
        let mut executable_header = None;
        if let Some(info_data) = optional_file(&app_bundle.join("Info.plist")) {
            match parse_dictionary(&info_data) {
                Some(info) => {
                    supported_platforms = strings(&info, "CFBundleSupportedPlatforms");
                    if let Some(executable) = string(&info, "CFBundleExecutable") {
                        executable_header = read_executable_header(app_bundle, &executable);
                    }
                }
                None => LOG.debug("bundle Info.plist not parsed", &[]),
            }
        }
        ProvisioningArtifact { profile_data, executable_header, supported_platforms }
    }
}

/// The file's bytes; `None` when it is absent or unreadable (the latter logged).
pub(crate) fn optional_file(path: &Path) -> Option<Vec<u8>> {
    if !path.exists() {
        return None;
    }
    match fs::read(path) {
        Ok(data) => Some(data),
        Err(error) => {
            LOG.debug("bundle file not read", &[("error", LogValue::error(&error))]);
            None
        }
    }
}

/// The head of the bundle's executable; `None` (logged) when it cannot be read or
/// `CFBundleExecutable` points outside the `.app` (a `../`, an absolute path or a symlink out of
/// it): the name comes from the artifact.
pub(crate) fn read_executable_header(bundle: &Path, executable: &str) -> Option<Vec<u8>> {
    let resolved = fs::canonicalize(bundle)
        .and_then(|root| fs::canonicalize(bundle.join(executable)).map(|candidate| (root, candidate)));
    let (root, candidate) = match resolved {
        Ok(paths) => paths,
        Err(error) => {
            LOG.debug("bundle executable header not read", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    if candidate == root || !candidate.starts_with(&root) {
        LOG.debug("bundle executable skipped: it resolves outside the .app", &[]);
        return None;
    }
    let mut header = Vec::new();
    match fs::File::open(&candidate).and_then(|file| file.take(HEADER_BYTE_LIMIT).read_to_end(&mut header)) {
        Ok(_) => (!header.is_empty()).then_some(header),
        Err(error) => {
            LOG.debug("bundle executable header not read", &[("error", LogValue::error(&error))]);
            None
        }
    }
}
