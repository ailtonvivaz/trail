//! Which device a selector names.
//!
//! A selector is one of:
//! - a canonical device ID, a reference prefix, an exact name or a unique platform (`ios`,
//!   `android`), see [`DeviceReferenceCatalog::resolve`];
//! - [`AUTOMATIC_SELECTOR`] (`@started`), the only device a call that names none may go to: a
//!   virtual device that is running or a physical one somebody asked to use;
//! - `@session:<clientInstanceId>:<selector>`, the default device of one client instance: the first
//!   successful resolution of `<selector>` binds it, and it never moves to another device.

use std::collections::{HashMap, HashSet};

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::device::device_reference::sort_deterministically;
use crate::{
    DeviceDescriptor, DeviceEnvironment, DeviceObservedState, DeviceReferenceCatalog, DeviceReferenceDigest,
    DeviceSelectionScope,
};

pub const AUTOMATIC_SELECTOR: &str = "@started";
pub const SESSION_SELECTOR_PREFIX: &str = "@session:";

/// The default a `@session:` selector carries, `None` for any other selector.
pub fn session_default(selector: &str) -> TrailResult<Option<&str>> {
    let Some(rest) = selector.strip_prefix(SESSION_SELECTOR_PREFIX) else {
        return Ok(None);
    };
    match rest.split_once(':') {
        Some((instance, default))
            if !instance.is_empty() && !default.is_empty() && !default.starts_with(SESSION_SELECTOR_PREFIX) =>
        {
            Ok(Some(default))
        }
        _ => Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid session device selector.")),
    }
}

/// Resolves any selector against one inventory.
///
/// `in_use` are the physical devices somebody asked to use. `bindings` is the memory of each client
/// instance's default device, keyed by the whole `@session:` selector; a failed resolution never
/// changes it. The inventory may be a cached one: when this fails and [`should_refresh_inventory`]
/// says so, the caller discovers again and retries once.
pub fn resolve_device_selector<'a, D: DeviceReferenceDigest>(
    selector: &str,
    scope: DeviceSelectionScope,
    devices: &'a [DeviceDescriptor],
    in_use: &HashSet<DeviceId>,
    references: &DeviceReferenceCatalog<D>,
    bindings: &mut HashMap<String, DeviceId>,
) -> TrailResult<&'a DeviceDescriptor> {
    if let Some(default) = session_default(selector)? {
        // A command's explicit target is a plain selector, so it never writes the default.
        if let Some(bound) = bindings.get(selector) {
            let Some(device) = devices.iter().find(|device| device.device_id == *bound) else {
                return Err(TrailError::new(
                    TrailErrorCode::DeviceNotFound,
                    "The device for this session is unavailable. Reconnect it or specify another device.",
                )
                .detail("deviceId", bound.as_str()));
            };
            return references.resolve(bound.as_str(), std::slice::from_ref(device), scope);
        }
        let device = resolve_device_selector(default, scope, devices, in_use, references, bindings)?;
        bindings.insert(selector.to_owned(), device.device_id.clone());
        return Ok(device);
    }

    if selector == AUTOMATIC_SELECTOR {
        // Started in every scope: a lifecycle operation does not guess among stopped devices.
        return only_device_running_or_in_use(devices, in_use);
    }

    references.resolve(selector, devices, scope)
}

/// A physical device is started as soon as it can be reached, so it counts only once somebody asked
/// to use it. Several devices are never guessed among.
fn only_device_running_or_in_use<'a>(
    devices: &'a [DeviceDescriptor],
    in_use: &HashSet<DeviceId>,
) -> TrailResult<&'a DeviceDescriptor> {
    let refusal = |code, message| TrailError::new(code, message).detail("selectionSource", "sole_started");
    let mut candidates: Vec<&DeviceDescriptor> =
        devices.iter().filter(|device| device.observed_state == DeviceObservedState::Started).collect();
    if candidates.is_empty() {
        return Err(refusal(TrailErrorCode::DeviceNotFound, "No started device is available."));
    }
    candidates.retain(|device| device.environment != DeviceEnvironment::Physical || in_use.contains(&device.device_id));
    sort_deterministically(&mut candidates);
    match candidates.as_slice() {
        [] => Err(refusal(
            TrailErrorCode::DeviceNotFound,
            "No simulator or emulator is running and no physical device is in use.",
        )
        .detail("reason", "not_in_use")),
        [only] => Ok(only),
        several => Err(several.iter().fold(
            refusal(TrailErrorCode::DeviceAmbiguous, "More than one started device is available.")
                .detail("candidateCount", several.len().to_string()),
            |error, device| error.detail("candidate", device.device_id.as_str()),
        )),
    }
}

/// Whether a failure against a cached inventory can be cured by discovering again. Known devices
/// never pay for discovery; only a miss does.
#[must_use]
pub fn should_refresh_inventory(error: &TrailError) -> bool {
    matches!(error.code, TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceAmbiguous)
}

#[cfg(test)]
mod tests {
    use DeviceObservedState::{Started, Stopped};

    use super::*;
    use crate::testing::*;

    #[derive(Default)]
    struct Catalog {
        devices: Vec<DeviceDescriptor>,
        in_use: HashSet<DeviceId>,
        bindings: HashMap<String, DeviceId>,
    }

    impl Catalog {
        fn resolve(&mut self, selector: &str) -> Result<DeviceDescriptor, TrailError> {
            resolve_device_selector(
                selector,
                DeviceSelectionScope::Started,
                &self.devices,
                &self.in_use,
                &DeviceReferenceCatalog::default(),
                &mut self.bindings,
            )
            .cloned()
        }
    }

    fn simulator(native: &str, name: &str) -> DeviceDescriptor {
        device(IosSimulator, native, name, Started)
    }

    #[test]
    fn canonical_short_name_platform_and_automatic_selectors_resolve() {
        let only = simulator("only", "iPhone 17");
        let mut catalog = Catalog { devices: vec![only.clone()], ..Catalog::default() };
        let reference =
            DeviceReferenceCatalog::default().references(&catalog.devices).unwrap()[&id(IosSimulator, "only")].clone();

        for selector in [only.device_id.as_str(), &reference[..4], &only.name, "ios", AUTOMATIC_SELECTOR] {
            assert_eq!(catalog.resolve(selector).as_ref(), Ok(&only), "{selector}");
        }
    }

    #[test]
    fn automatic_selector_errors_name_their_source() {
        let mut catalog = Catalog { devices: vec![device(IosSimulator, "off", "Off", Stopped)], ..Catalog::default() };
        let none = catalog.resolve(AUTOMATIC_SELECTOR).unwrap_err();
        assert_eq!(none.code, TrailErrorCode::DeviceNotFound);
        assert_eq!(details(&none), [("selectionSource", "sole_started")]);

        catalog.devices = vec![simulator("b", "B"), simulator("a", "A")];
        let several = catalog.resolve(AUTOMATIC_SELECTOR).unwrap_err();
        assert_eq!(several.code, TrailErrorCode::DeviceAmbiguous);
        assert_eq!(
            details(&several),
            [
                ("selectionSource", "sole_started"),
                ("candidateCount", "2"),
                ("candidate", "ios-simulator:a"),
                ("candidate", "ios-simulator:b"),
            ]
        );
    }

    #[test]
    fn a_phone_within_reach_counts_only_once_somebody_asked_to_use_it() {
        let (running, iphone, pixel) = (
            simulator("sim", "iPhone 17"),
            device(IosDevice, "phone", "Test iPhone", Started),
            device(AndroidDevice, "TESTSERIAL01", "Pixel 9", Started),
        );
        let mut catalog =
            Catalog { devices: vec![iphone.clone(), running.clone(), pixel.clone()], ..Catalog::default() };
        assert_eq!(catalog.resolve(AUTOMATIC_SELECTOR).as_ref(), Ok(&running));

        catalog.in_use.insert(iphone.device_id.clone());
        let both = catalog.resolve(AUTOMATIC_SELECTOR).unwrap_err();
        assert_eq!(both.code, TrailErrorCode::DeviceAmbiguous);
        assert_eq!(
            details(&both),
            [
                ("selectionSource", "sole_started"),
                ("candidateCount", "2"),
                ("candidate", "ios-simulator:sim"),
                ("candidate", "ios-device:phone"),
            ]
        );

        catalog.devices = vec![iphone.clone(), pixel.clone()];
        assert_eq!(catalog.resolve(AUTOMATIC_SELECTOR).as_ref(), Ok(&iphone));
    }

    #[test]
    fn phones_nobody_uses_are_never_picked_even_a_single_one() {
        let phone = device(IosDevice, "phone", "Test iPhone", Started);
        let mut catalog = Catalog { devices: vec![phone.clone()], ..Catalog::default() };
        let session = "@session:one:@started";

        for selector in [AUTOMATIC_SELECTOR, session] {
            let refused = catalog.resolve(selector).unwrap_err();
            assert_eq!(refused.code, TrailErrorCode::DeviceNotFound, "{selector}");
            assert_eq!(details(&refused), [("selectionSource", "sole_started"), ("reason", "not_in_use")]);
        }
        // Naming it is enough, in any form.
        for selector in [phone.device_id.as_str(), "Test iPhone", "ios"] {
            assert_eq!(catalog.resolve(selector).as_ref(), Ok(&phone), "{selector}");
        }

        // The client keeps the phone it was given while in use.
        catalog.in_use.insert(phone.device_id.clone());
        assert_eq!(catalog.resolve(session).as_ref(), Ok(&phone));
        catalog.in_use.clear();
        assert_eq!(catalog.resolve(session).as_ref(), Ok(&phone));
    }

    #[test]
    fn session_selectors_are_parsed_strictly() {
        assert_eq!(session_default("@started"), Ok(None));
        assert_eq!(session_default("@session:one:ios-simulator:a"), Ok(Some("ios-simulator:a")));
        for selector in
            ["@session:", "@session:one", "@session:one:", "@session::@started", "@session:one:@session:two:ios"]
        {
            let error = session_default(selector).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{selector}");
            assert!(error.details.is_empty());
        }
    }

    #[test]
    fn two_clients_keep_independent_defaults_through_overrides_and_disconnection() {
        let a = simulator("a", "First");
        let b = simulator("b", "Second");
        let mut catalog = Catalog { devices: vec![a.clone()], ..Catalog::default() };
        let first = "@session:cli-first:@started";
        let second = "@session:mcp-second:Second";

        assert_eq!(catalog.resolve(first).as_ref(), Ok(&a));
        catalog.devices = vec![a.clone(), b.clone()];
        assert_eq!(catalog.resolve(second).as_ref(), Ok(&b));
        let error = catalog.resolve("@session:third:@started").unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceAmbiguous);
        assert_eq!(catalog.resolve(first).as_ref(), Ok(&a));
        assert_eq!(catalog.resolve(b.device_id.as_str()).as_ref(), Ok(&b));
        assert_eq!(catalog.resolve(first).as_ref(), Ok(&a));

        catalog.devices = vec![b.clone()];
        let error = catalog.resolve(first).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
        assert_eq!(details(&error), [("deviceId", a.device_id.as_str())]);
        assert_eq!(catalog.resolve(second).as_ref(), Ok(&b));

        catalog.devices = vec![a.clone(), b.clone()];
        assert_eq!(catalog.resolve(first).as_ref(), Ok(&a));
    }

    #[test]
    fn a_replacement_with_the_same_name_and_platform_cannot_inherit_a_binding() {
        let original = simulator("a", "Phone");
        let replacement = simulator("b", "Phone");
        let mut catalog = Catalog::default();
        assert!(catalog.resolve("@session:one:@started").is_err());

        let defaults = ["@session:one:@started", "@session:two:Phone", "@session:three:ios"];
        catalog.devices = vec![original.clone()];
        for selector in defaults {
            assert_eq!(catalog.resolve(selector).as_ref(), Ok(&original));
        }
        catalog.devices = vec![replacement.clone()];
        for selector in defaults {
            let error = catalog.resolve(selector).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
        }
        assert_eq!(catalog.resolve("Phone").as_ref(), Ok(&replacement));
    }
}
