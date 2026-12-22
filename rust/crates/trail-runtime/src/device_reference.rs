//! Short human references for device IDs, and resolution of a selector against an inventory.

use std::collections::{BTreeMap, BTreeSet};

use sha2::{Digest, Sha256};
use trail_api::{
    DeviceDescriptor, DeviceEnvironment, DeviceObservedState, DevicePlatform, DevicePresence,
    ErrorCode, TrailError,
};
use unicode_normalization::UnicodeNormalization;

use crate::DeviceId;

/// Turns a canonical device ID into the lowercase hexadecimal digest its reference is cut from.
pub trait DeviceReferenceDigest {
    fn digest(&self, canonical_device_id: &str) -> String;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct Sha256DeviceReferenceDigest;

impl DeviceReferenceDigest for Sha256DeviceReferenceDigest {
    fn digest(&self, canonical_device_id: &str) -> String {
        Sha256::digest(canonical_device_id.as_bytes())
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }
}

/// Which devices a selector may name.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DeviceSelectionScope {
    /// Session-scoped operations need a ready device.
    Started,
    /// Lifecycle operations (start, stop) name a device in any state.
    Discovered,
}

/// Deterministic, inventory-scoped human references for canonical device IDs.
///
/// References are presentation values, never identities. They are recomputed from the canonical ID
/// and extended only when the visible inventory contains a collision.
#[derive(Debug, Clone)]
pub struct DeviceReferenceCatalog<D = Sha256DeviceReferenceDigest> {
    default_display_length: usize,
    minimum_accepted_length: usize,
    digester: D,
}

impl Default for DeviceReferenceCatalog {
    fn default() -> Self {
        Self::new(
            Self::DEFAULT_DISPLAY_LENGTH,
            Self::MINIMUM_ACCEPTED_LENGTH,
            Sha256DeviceReferenceDigest,
        )
    }
}

impl DeviceReferenceCatalog {
    pub const DEFAULT_DISPLAY_LENGTH: usize = 8;
    pub const MINIMUM_ACCEPTED_LENGTH: usize = 4;
}

impl<D: DeviceReferenceDigest> DeviceReferenceCatalog<D> {
    /// # Panics
    ///
    /// When the minimum accepted length is zero or longer than the display length.
    #[must_use]
    pub fn new(default_display_length: usize, minimum_accepted_length: usize, digester: D) -> Self {
        assert!(default_display_length >= minimum_accepted_length);
        assert!(minimum_accepted_length > 0);
        Self {
            default_display_length,
            minimum_accepted_length,
            digester,
        }
    }

    /// The display reference of every device in the inventory.
    pub fn references<'a>(
        &self,
        devices: impl IntoIterator<Item = &'a DeviceDescriptor>,
    ) -> Result<BTreeMap<DeviceId, String>, TrailError> {
        let ids: BTreeSet<&str> = devices
            .into_iter()
            .map(|device| device.device_id.as_str())
            .collect();
        let mut digests = BTreeMap::new();
        for raw in ids {
            let id = DeviceId::parse(raw)?;
            let digest = self.digester.digest(raw).to_lowercase();
            if digest.len() < self.default_display_length
                || !digest.bytes().all(is_lowercase_hexadecimal)
            {
                return Err(TrailError::new(
                    ErrorCode::Internal,
                    "The device reference digest is invalid.",
                )
                .detail("deviceId", raw));
            }
            digests.insert(id, digest);
        }

        let mut references = BTreeMap::new();
        for (id, digest) in &digests {
            let mut length = self.default_display_length;
            while digests.iter().any(|(other_id, other)| {
                other_id != id && prefix(other, length) == prefix(digest, length)
            }) {
                length += 1;
                if length > digest.len() {
                    return Err(TrailError::new(
                        ErrorCode::DeviceIdentityConflict,
                        "Two canonical device IDs produced the same reference digest.",
                    )
                    .detail("deviceId", id.as_str()));
                }
            }
            references.insert(id.clone(), prefix(digest, length).to_owned());
        }
        Ok(references)
    }

    /// The device a canonical ID, reference prefix, exact name or unique platform names.
    pub fn resolve<'a>(
        &self,
        selector: &str,
        devices: &'a [DeviceDescriptor],
        scope: DeviceSelectionScope,
    ) -> Result<&'a DeviceDescriptor, TrailError> {
        match self.find(selector, devices, scope) {
            // A selector that names a known device that is not started (an unplugged phone, a
            // stopped simulator) says so, whatever form it takes, as a canonical ID already does.
            Err(missing)
                if scope == DeviceSelectionScope::Started
                    && missing.code == ErrorCode::DeviceNotFound =>
            {
                match self.find(selector, devices, DeviceSelectionScope::Discovered) {
                    Ok(known) => require_started(known, selector),
                    Err(other)
                        if matches!(
                            other.code,
                            ErrorCode::DeviceNotFound | ErrorCode::DeviceAmbiguous
                        ) =>
                    {
                        Err(missing)
                    }
                    Err(other) => Err(other),
                }
            }
            result => result,
        }
    }

    fn find<'a>(
        &self,
        selector: &str,
        devices: &'a [DeviceDescriptor],
        scope: DeviceSelectionScope,
    ) -> Result<&'a DeviceDescriptor, TrailError> {
        if selector.is_empty() {
            return Err(TrailError::new(
                ErrorCode::InvalidArgument,
                "The device selector is invalid.",
            )
            .detail("selector", selector)
            .detail("reason", "empty"));
        }

        // A resolved ID can outlive the device's presence, including while awaiting confirmation.
        // Never reinterpret that identity as another device's display name.
        if let Ok(id) = DeviceId::parse(selector) {
            let matches = devices
                .iter()
                .filter(|device| device.device_id == id.as_str());
            let device = require_unique(matches.collect(), selector, "canonical")?;
            return match scope {
                DeviceSelectionScope::Started => require_started(device, selector),
                DeviceSelectionScope::Discovered => Ok(device),
            };
        }

        let mut eligible: Vec<&DeviceDescriptor> = devices
            .iter()
            .filter(|device| {
                scope == DeviceSelectionScope::Discovered
                    || device.observed_state == DeviceObservedState::Started
            })
            .collect();
        sort_deterministically(&mut eligible);
        // Computed for every form, so an inventory with conflicting identities never resolves.
        self.references(eligible.iter().copied())?;

        if selector.len() >= self.minimum_accepted_length
            && selector.bytes().all(is_lowercase_hexadecimal)
        {
            // A display reference is a prefix of the digest, so the digest covers both.
            let matches: Vec<_> = eligible
                .iter()
                .copied()
                .filter(|device| {
                    self.digester
                        .digest(&device.device_id)
                        .to_lowercase()
                        .starts_with(selector)
                })
                .collect();
            if !matches.is_empty() {
                return require_unique(matches, selector, "reference");
            }
        }

        let name_matches: Vec<_> = eligible
            .iter()
            .copied()
            .filter(|device| device.name.nfc().eq(selector.nfc()))
            .collect();
        if !name_matches.is_empty() {
            return require_unique(name_matches, selector, "name");
        }

        if let Some(platform) = [DevicePlatform::Ios, DevicePlatform::Android]
            .into_iter()
            .find(|platform| platform.as_str() == selector)
        {
            let matches = eligible
                .into_iter()
                .filter(|device| device.platform == platform)
                .collect();
            return require_unique(matches, selector, "platform");
        }

        Err(TrailError::new(
            ErrorCode::DeviceNotFound,
            "The device selector did not match a started device.",
        )
        .detail("selector", selector)
        .detail("candidateCount", "0"))
    }
}

/// The order candidates are listed in: platform, environment, name, canonical ID.
pub(crate) fn sort_deterministically(devices: &mut [&DeviceDescriptor]) {
    devices.sort_by_cached_key(|device| {
        let platform = match device.platform {
            DevicePlatform::Ios => 0,
            DevicePlatform::Android => 1,
        };
        let environment = match device.environment {
            DeviceEnvironment::Simulator => 0,
            DeviceEnvironment::Emulator => 1,
            DeviceEnvironment::Physical => 2,
        };
        (
            platform,
            environment,
            device.name.nfc().collect::<String>(),
            device.device_id.clone(),
        )
    });
}

fn require_unique<'a>(
    matches: Vec<&'a DeviceDescriptor>,
    selector: &str,
    kind: &str,
) -> Result<&'a DeviceDescriptor, TrailError> {
    match matches.as_slice() {
        [] => Err(TrailError::new(
            ErrorCode::DeviceNotFound,
            "The device selector did not match a started device.",
        )
        .detail("selector", selector)
        .detail("selectorKind", kind)
        .detail("candidateCount", "0")),
        [only] => Ok(only),
        several => {
            let error = TrailError::new(
                ErrorCode::DeviceAmbiguous,
                "The device selector matched more than one started device.",
            )
            .detail("selector", selector)
            .detail("selectorKind", kind)
            .detail("candidateCount", several.len().to_string());
            Err(several.iter().fold(error, |error, device| {
                error.detail("candidate", device.device_id.as_str())
            }))
        }
    }
}

fn require_started<'a>(
    device: &'a DeviceDescriptor,
    selector: &str,
) -> Result<&'a DeviceDescriptor, TrailError> {
    if device.observed_state == DeviceObservedState::Started {
        return Ok(device);
    }
    let error = TrailError::new(
        ErrorCode::DeviceNotReady,
        "The selected device is not started.",
    )
    .detail("selector", selector)
    .detail("deviceId", device.device_id.as_str())
    .detail("observedState", device.observed_state.as_str());
    Err(if device.presence == Some(DevicePresence::Disconnected) {
        error.detail("reason", "disconnected")
    } else {
        error
    })
}

fn prefix(digest: &str, length: usize) -> &str {
    digest.get(..length).unwrap_or(digest)
}

fn is_lowercase_hexadecimal(byte: u8) -> bool {
    matches!(byte, b'0'..=b'9' | b'a'..=b'f')
}

#[cfg(test)]
mod tests {
    use DeviceObservedState::{Started, Stopped};
    use DeviceSelectionScope::Discovered;

    use super::*;
    use crate::test_support::*;

    struct FakeDigest(Vec<(String, String)>);

    impl DeviceReferenceDigest for FakeDigest {
        fn digest(&self, canonical_device_id: &str) -> String {
            self.0
                .iter()
                .find(|(id, _)| id == canonical_device_id)
                .map_or_else(|| "f".repeat(64), |(_, digest)| digest.clone())
        }
    }

    #[test]
    fn references_are_deterministic_and_namespace_sensitive() {
        let mut devices = vec![
            device(IosSimulator, "shared", "iPhone", Started),
            device(AndroidEmulator, "shared", "Pixel", Started),
        ];
        let catalog = DeviceReferenceCatalog::default();

        let first = catalog.references(&devices).unwrap();
        devices.reverse();
        let second = catalog.references(&devices).unwrap();

        assert_eq!(first, second);
        assert_eq!(first.len(), 2);
        assert_eq!(first.values().collect::<BTreeSet<_>>().len(), 2);
        assert!(first.values().all(|reference| reference.len() >= 8));
    }

    #[test]
    fn the_default_reference_is_a_sha256_prefix_of_the_canonical_id() {
        // The FIPS 180-2 "abc" vector.
        assert_eq!(
            Sha256DeviceReferenceDigest.digest("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn a_forced_collision_extends_display_references() {
        let devices = [
            device(IosSimulator, "one", "iPhone One", Started),
            device(IosSimulator, "two", "iPhone Two", Started),
        ];
        let catalog = DeviceReferenceCatalog::new(
            8,
            4,
            FakeDigest(vec![
                (
                    devices[0].device_id.clone(),
                    format!("12345678a{}", "0".repeat(55)),
                ),
                (
                    devices[1].device_id.clone(),
                    format!("12345678b{}", "0".repeat(55)),
                ),
            ]),
        );

        let references = catalog.references(&devices).unwrap();

        assert_eq!(references[&id(IosSimulator, "one")], "12345678a");
        assert_eq!(references[&id(IosSimulator, "two")], "12345678b");
        assert_eq!(
            catalog.resolve("12345678a", &devices, DeviceSelectionScope::Started),
            Ok(&devices[0])
        );
        let error = catalog
            .resolve("1234", &devices, DeviceSelectionScope::Started)
            .unwrap_err();
        assert_eq!(error.code, ErrorCode::DeviceAmbiguous);
    }

    #[test]
    fn identical_digests_are_an_identity_conflict() {
        let devices = [
            device(IosSimulator, "one", "iPhone One", Started),
            device(IosSimulator, "two", "iPhone Two", Started),
        ];
        let catalog = DeviceReferenceCatalog::new(8, 4, FakeDigest(Vec::new()));

        let error = catalog.references(&devices).unwrap_err();

        assert_eq!(error.code, ErrorCode::DeviceIdentityConflict);
    }

    #[test]
    fn selectors_accept_canonical_id_unique_name_and_unique_platform() {
        let devices = [
            device(IosSimulator, "ios", "iPhone 17", Started),
            device(AndroidEmulator, "android", "Pixel 9", Started),
        ];

        for selector in [devices[0].device_id.as_str(), "iPhone 17", "ios"] {
            assert_eq!(
                DeviceReferenceCatalog::default().resolve(
                    selector,
                    &devices,
                    DeviceSelectionScope::Started
                ),
                Ok(&devices[0])
            );
        }
    }

    #[test]
    fn names_match_by_canonical_equivalence() {
        let devices = [device(IosSimulator, "one", "Jose\u{301}", Started)];

        assert_eq!(
            DeviceReferenceCatalog::default().resolve(
                "Jos\u{e9}",
                &devices,
                DeviceSelectionScope::Started
            ),
            Ok(&devices[0])
        );
    }

    #[test]
    fn lifecycle_scope_names_a_stopped_device_and_session_scope_refuses_it_as_not_started() {
        let devices = [
            device(IosSimulator, "stopped", "iPhone 17 Pro", Stopped),
            device(AndroidEmulator, "android", "Pixel 9", Started),
        ];
        let catalog = DeviceReferenceCatalog::default();
        let reference = catalog.references(&devices).unwrap()[&id(IosSimulator, "stopped")].clone();
        let canonical = devices[0].device_id.clone();

        for selector in [&canonical, &reference, "iPhone 17 Pro", "ios"] {
            assert_eq!(
                catalog.resolve(selector, &devices, Discovered),
                Ok(&devices[0])
            );
            // Any form of the selector says the device is there but not started, never unknown.
            let error = catalog
                .resolve(selector, &devices, DeviceSelectionScope::Started)
                .unwrap_err();
            assert_eq!(error.code, ErrorCode::DeviceNotReady);
            assert_eq!(
                details(&error),
                [
                    ("selector", selector),
                    ("deviceId", canonical.as_str()),
                    ("observedState", "stopped"),
                ]
            );
        }
    }

    #[test]
    fn a_missing_canonical_id_cannot_select_another_device_by_name() {
        let original = device(IosSimulator, "one", "Example", Started);
        let selector = original.device_id.clone();
        let replacement = device(IosSimulator, "two", &selector, Started);
        let catalog = DeviceReferenceCatalog::default();

        for scope in [DeviceSelectionScope::Started, Discovered] {
            let both = [replacement.clone(), original.clone()];
            assert_eq!(catalog.resolve(&selector, &both, scope), Ok(&original));
            let only = [replacement.clone()];
            let error = catalog.resolve(&selector, &only, scope).unwrap_err();
            assert_eq!(error.code, ErrorCode::DeviceNotFound);
        }
    }

    #[test]
    fn platform_and_name_ambiguity_never_select_the_first_device() {
        let devices = [
            device(IosSimulator, "two", "iPhone", Started),
            device(IosSimulator, "one", "iPhone", Started),
        ];

        for (selector, kind) in [("ios", "platform"), ("iPhone", "name")] {
            let error = DeviceReferenceCatalog::default()
                .resolve(selector, &devices, DeviceSelectionScope::Started)
                .unwrap_err();
            assert_eq!(error.code, ErrorCode::DeviceAmbiguous);
            assert_eq!(
                details(&error),
                [
                    ("selector", selector),
                    ("selectorKind", kind),
                    ("candidateCount", "2"),
                    ("candidate", "ios-simulator:one"),
                    ("candidate", "ios-simulator:two"),
                ]
            );
        }
    }

    #[test]
    fn empty_and_unknown_selectors_are_typed_errors() {
        let devices = [device(IosSimulator, "one", "iPhone", Started)];
        let catalog = DeviceReferenceCatalog::default();

        let empty = catalog
            .resolve("", &devices, DeviceSelectionScope::Started)
            .unwrap_err();
        assert_eq!(empty.code, ErrorCode::InvalidArgument);
        assert_eq!(details(&empty), [("selector", ""), ("reason", "empty")]);

        let unknown = catalog
            .resolve("Nothing", &devices, DeviceSelectionScope::Started)
            .unwrap_err();
        assert_eq!(unknown.code, ErrorCode::DeviceNotFound);
        assert_eq!(
            details(&unknown),
            [("selector", "Nothing"), ("candidateCount", "0")]
        );
    }
}
