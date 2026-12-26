use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};

use trail_logging::LogValue;

use crate::LOG;
use crate::property_list::read_property_list;
use crate::toolchain_resolver::{ReadPropertyList, run_tool};
use crate::version::IosSimulatorVersion;

pub type ContentsOfDirectory = Arc<dyn Fn(&Path) -> Option<Vec<String>> + Send + Sync>;
pub type SignatureChainsToApple = Arc<dyn Fn(&Path) -> bool + Send + Sync>;
type Answers = HashMap<(IosSimulatorVersion, Option<PathBuf>), Option<PathBuf>>;

/// Finds an installed Xcode that can drive this Mac's simulator, for Trail's own use.
///
/// Trail does not scan to pick a toolchain in general: the Xcode the person selected is a statement
/// every other Apple tool obeys, and this type is not that coming back. It runs in one case only:
/// the selected Xcode is older than the global `CoreSimulator`, which is the one combination where
/// the host frameworks no longer match the simulator, and where nothing the person could do is
/// cheap.
///
/// What a found bundle has to clear before Trail will load code out of it:
///
/// 1. **Location**: directly inside `/Applications`, not anywhere a download might land.
/// 2. **Identity**: `CFBundleIdentifier` is exactly `com.apple.dt.Xcode`.
/// 3. **Signature**: the code signature chains to Apple's anchor. A bundle can claim the identifier
///    and the version in its own plist; it cannot claim Apple's anchor.
///
/// Only then does the candidate go through the resolver's ordinary `inspect`, the same one a
/// selected directory goes through. The answer is cached per instance, because verifying a signature
/// costs a subprocess and the answer cannot change without an install.
#[derive(Clone)]
pub struct IosSimulatorXcodeDiscovery {
    pub applications_directory: PathBuf,
    pub contents_of_directory: ContentsOfDirectory,
    pub read_property_list: ReadPropertyList,
    pub signature_chains_to_apple: SignatureChainsToApple,
    cache: Arc<Mutex<Answers>>,
}

impl Default for IosSimulatorXcodeDiscovery {
    fn default() -> Self {
        Self::new(
            Self::APPLICATIONS_DIRECTORY,
            Arc::new(|path| {
                let entries = std::fs::read_dir(path).ok()?;
                Some(entries.flatten().filter_map(|entry| entry.file_name().into_string().ok()).collect())
            }),
            Arc::new(read_property_list),
            Arc::new(verify_apple_signature),
        )
    }
}

impl IosSimulatorXcodeDiscovery {
    pub const APPLICATIONS_DIRECTORY: &'static str = "/Applications";
    pub const XCODE_BUNDLE_IDENTIFIER: &'static str = "com.apple.dt.Xcode";

    pub fn new(
        applications_directory: impl Into<PathBuf>,
        contents_of_directory: ContentsOfDirectory,
        read_property_list: ReadPropertyList,
        signature_chains_to_apple: SignatureChainsToApple,
    ) -> Self {
        Self {
            applications_directory: applications_directory.into(),
            contents_of_directory,
            read_property_list,
            signature_chains_to_apple,
            cache: Arc::default(),
        }
    }

    /// The developer directory of the installed Xcode closest to `version` from above, skipping
    /// `excluding` (the one already rejected) and anything that fails the three checks.
    ///
    /// Closest from above, not newest: the simulator asks for a generation, not for the largest
    /// number on the Mac.
    pub fn developer_directory(&self, version: IosSimulatorVersion, excluding: Option<&Path>) -> Option<PathBuf> {
        let key = (version, excluding.map(Path::to_owned));
        if let Some(answer) = self.cache.lock().unwrap_or_else(PoisonError::into_inner).get(&key) {
            return answer.clone();
        }
        let mut best: Option<(IosSimulatorVersion, PathBuf)> = None;
        for entry in (self.contents_of_directory)(&self.applications_directory).unwrap_or_default() {
            if !entry.ends_with(".app") {
                continue;
            }
            let bundle = self.applications_directory.join(entry);
            let developer = bundle.join("Contents/Developer");
            if Some(developer.as_path()) == excluding {
                continue;
            }
            let Some(found) = self.accepted_version(&bundle).filter(|found| *found >= version) else { continue };
            if best.as_ref().is_none_or(|(version, _)| found < *version) {
                best = Some((found, developer));
            }
        }
        let answer = best.map(|(_, path)| path);
        self.cache.lock().unwrap_or_else(PoisonError::into_inner).insert(key, answer.clone());
        answer
    }

    /// `None` unless the bundle is an Apple-signed Xcode whose version can be read.
    fn accepted_version(&self, bundle: &Path) -> Option<IosSimulatorVersion> {
        let info = (self.read_property_list)(&bundle.join("Contents/Info.plist"))?;
        if info.get("CFBundleIdentifier")?.as_string()? != Self::XCODE_BUNDLE_IDENTIFIER {
            return None;
        }
        let version = (self.read_property_list)(&bundle.join("Contents/version.plist"))?;
        let version = IosSimulatorVersion::parse(version.get("CFBundleShortVersionString")?.as_string()?)?;
        // Last, because it is the only check that costs a subprocess.
        if !(self.signature_chains_to_apple)(bundle) {
            LOG.notice(
                "Ignoring a bundle that claims to be Xcode but is not signed by Apple",
                &[("bundle", LogValue::private(bundle.display()))],
            );
            return None;
        }
        Some(version)
    }
}

/// `codesign -v -R='anchor apple'`: exit 0 only when the signature is valid AND the chain ends at
/// Apple's root. Ad-hoc, self-signed and Developer ID bundles all fail it.
///
/// The requirement has to arrive as one `-R=<requirement>` argument. Passing it as a separate value
/// makes `codesign` read it as a path ("Error reading constraint"), which fails for the wrong reason
/// and would refuse every Xcode.
fn verify_apple_signature(bundle: &Path) -> bool {
    match run_tool("/usr/bin/codesign", ["-v".as_ref(), "-R=anchor apple".as_ref(), bundle.as_os_str()]) {
        Ok(_) => true,
        Err(error) => {
            LOG.debug(
                "A bundle's signature does not chain to Apple",
                &[("bundle", LogValue::private(bundle.display())), ("cause", LogValue::error(&error))],
            );
            false
        }
    }
}
