//! Which device an operation is for: the client's selection policy and the daemon's selector
//! grammar.
//!
//! A selector is one of:
//! - a canonical device ID, a reference prefix, an exact name or a unique platform (`ios`,
//!   `android`), see [`DeviceReferenceCatalog::resolve`];
//! - [`AUTOMATIC_SELECTOR`] (`@started`), the sole started device;
//! - `@session:<clientInstanceId>:<selector>`, the default device of one client instance: the first
//!   successful resolution of `<selector>` binds it, and it never moves to another device.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};

use crate::device::device_reference::sort_deterministically;
use crate::{
    DeviceDescriptor, DeviceObservedState, DevicePresence, DeviceReferenceCatalog,
    DeviceReferenceDigest, DeviceSelectionScope,
};

pub const AUTOMATIC_SELECTOR: &str = "@started";
pub const SESSION_SELECTOR_PREFIX: &str = "@session:";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum DeviceSelectionSource {
    CommandOption,
    ProcessEnvironment,
    SoleStartedDevice,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct DeviceSelection {
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub source: DeviceSelectionSource,
}

/// Pure selection policy: command option, then process environment, then the sole started device.
/// Reading process arguments and environment is the command line's job.
pub struct DeviceSelector;

impl DeviceSelector {
    /// Selection from selectors as a person typed them.
    pub fn select(
        command_option: Option<&str>,
        process_environment: Option<&str>,
        devices: &[DeviceDescriptor],
    ) -> TrailResult<DeviceSelection> {
        let references = DeviceReferenceCatalog::default();
        let chosen = command_option
            .map(|selector| (selector, DeviceSelectionSource::CommandOption))
            .or_else(|| {
                process_environment
                    .map(|selector| (selector, DeviceSelectionSource::ProcessEnvironment))
            });
        let Some((selector, source)) = chosen else {
            return sole_started_selection(devices);
        };
        let device = references.resolve(selector, devices, DeviceSelectionScope::Started)?;
        Ok(DeviceSelection {
            device_id: device.device_id.clone(),
            source,
        })
    }

    /// Selection from canonical IDs, which are taken as given: the inventory is only read to infer
    /// the sole started device.
    pub fn select_ids(
        command_option: Option<DeviceId>,
        process_environment: Option<DeviceId>,
        devices: &[DeviceDescriptor],
    ) -> TrailResult<DeviceSelection> {
        if let Some(device_id) = command_option {
            return Ok(DeviceSelection {
                device_id,
                source: DeviceSelectionSource::CommandOption,
            });
        }
        if let Some(device_id) = process_environment {
            return Ok(DeviceSelection {
                device_id,
                source: DeviceSelectionSource::ProcessEnvironment,
            });
        }
        sole_started_selection(devices)
    }
}

/// The only started device: none is a typed absence, several are an ambiguity that names them
/// sorted.
fn sole_started_selection(devices: &[DeviceDescriptor]) -> TrailResult<DeviceSelection> {
    let mut candidates = started(devices);
    sort_deterministically(&mut candidates);
    match candidates.as_slice() {
        [] => Err(TrailError::new(
            TrailErrorCode::DeviceNotFound,
            "No started device is eligible; select a device explicitly.",
        )
        .detail("candidateCount", "0")),
        [only] => Ok(DeviceSelection {
            device_id: only.device_id.clone(),
            source: DeviceSelectionSource::SoleStartedDevice,
        }),
        several => Err(several.iter().fold(
            TrailError::new(
                TrailErrorCode::DeviceAmbiguous,
                "More than one started device is eligible; select one explicitly.",
            ),
            |error, device| error.detail("candidate", device.device_id.as_str()),
        )),
    }
}

fn started(devices: &[DeviceDescriptor]) -> Vec<&DeviceDescriptor> {
    devices
        .iter()
        .filter(|device| device.observed_state == DeviceObservedState::Started)
        .collect()
}

/// The daemon's memory of each client instance's default device, keyed by the whole
/// `@session:` selector. It mirrors the `bindings` of the daemon's resident device catalog: it
/// lives as long as the daemon, and invalidating the discovered inventory leaves it untouched, so
/// a missing device cannot transfer a binding.
pub trait SessionBindings {
    fn bound_device(&self, selector: &str) -> Option<DeviceId>;
    fn bind(&mut self, selector: &str, device: DeviceId);
}

impl SessionBindings for HashMap<String, DeviceId> {
    fn bound_device(&self, selector: &str) -> Option<DeviceId> {
        self.get(selector).cloned()
    }

    fn bind(&mut self, selector: &str, device: DeviceId) {
        self.insert(selector.to_owned(), device);
    }
}

/// The default a `@session:` selector carries, `None` for any other selector.
pub fn session_default(selector: &str) -> TrailResult<Option<&str>> {
    let Some(rest) = selector.strip_prefix(SESSION_SELECTOR_PREFIX) else {
        return Ok(None);
    };
    match rest.split_once(':') {
        Some((instance, default))
            if !instance.is_empty()
                && !default.is_empty()
                && !default.starts_with(SESSION_SELECTOR_PREFIX) =>
        {
            Ok(Some(default))
        }
        _ => Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Invalid session device selector.",
        )),
    }
}

/// Resolves any selector against one inventory.
///
/// The inventory may be a cached one: when this fails and [`should_refresh_inventory`] says so, the
/// caller discovers again and retries once. A failed resolution never changes the bindings.
pub fn resolve_device_selector<'a, D: DeviceReferenceDigest>(
    selector: &str,
    scope: DeviceSelectionScope,
    devices: &'a [DeviceDescriptor],
    references: &DeviceReferenceCatalog<D>,
    bindings: &mut dyn SessionBindings,
) -> TrailResult<&'a DeviceDescriptor> {
    if let Some(default) = session_default(selector)? {
        // A command's explicit target is a plain selector, so it never writes the default.
        if let Some(bound) = bindings.bound_device(selector) {
            let Some(index) = devices.iter().position(|device| device.device_id == bound) else {
                return Err(TrailError::new(
                    TrailErrorCode::DeviceNotFound,
                    "The device for this session is unavailable. Reconnect it or specify another device.",
                )
                .detail("deviceId", bound.as_str()));
            };
            return references.resolve(bound.as_str(), &devices[index..=index], scope);
        }
        let device = resolve_device_selector(default, scope, devices, references, bindings)?;
        bindings.bind(selector, device.device_id.clone());
        return Ok(device);
    }

    if selector == AUTOMATIC_SELECTOR {
        // Started in every scope: a lifecycle operation does not guess among stopped devices.
        let candidates = started(devices);
        return match candidates.as_slice() {
            [] => Err(TrailError::new(
                TrailErrorCode::DeviceNotFound,
                "No started device is available.",
            )
            .detail("selectionSource", "sole_started")),
            [only] => Ok(only),
            several => Err(TrailError::new(
                TrailErrorCode::DeviceAmbiguous,
                "More than one started device is available.",
            )
            .detail("selectionSource", "sole_started")
            .detail("candidateCount", several.len().to_string())),
        };
    }

    references.resolve(selector, devices, scope)
}

/// Whether a failure against a cached inventory can be cured by discovering again. Known devices
/// never pay for discovery; only a miss does.
#[must_use]
pub fn should_refresh_inventory(error: &TrailError) -> bool {
    matches!(
        error.code,
        TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceAmbiguous
    )
}

/// The device a selector names, ready to be operated on. A remembered physical device that is not
/// connected resolves for listing and forgetting only ([`resolve_known_device`]): every other
/// operation reports `device_not_ready` with `reason=disconnected`.
pub fn resolve_operable_device<D: DeviceReferenceDigest>(
    selector: &str,
    scope: DeviceSelectionScope,
    devices: &[DeviceDescriptor],
    references: &DeviceReferenceCatalog<D>,
    bindings: &mut dyn SessionBindings,
) -> TrailResult<DeviceId> {
    let device = resolve_device_selector(selector, scope, devices, references, bindings)?;
    if device.presence == Some(DevicePresence::Disconnected) {
        return Err(TrailError::new(
            TrailErrorCode::DeviceNotReady,
            "The device is not connected.",
        )
        .detail("deviceId", device.device_id.as_str())
        .detail("reason", "disconnected"));
    }
    Ok(device.device_id.clone())
}

/// The device a selector names among everything listed, connected or not.
pub fn resolve_known_device<D: DeviceReferenceDigest>(
    selector: &str,
    devices: &[DeviceDescriptor],
    references: &DeviceReferenceCatalog<D>,
    bindings: &mut dyn SessionBindings,
) -> TrailResult<DeviceId> {
    let device = resolve_device_selector(
        selector,
        DeviceSelectionScope::Discovered,
        devices,
        references,
        bindings,
    )?;
    Ok(device.device_id.clone())
}

/// The device a crash query names. A stored crash outlives its device: a canonical ID is taken as
/// is (even for a deleted simulator); otherwise started devices come first, so a name or platform
/// that one booted device answers stays unambiguous, then any known device.
pub fn resolve_crash_device<D: DeviceReferenceDigest>(
    selector: &str,
    devices: &[DeviceDescriptor],
    references: &DeviceReferenceCatalog<D>,
    bindings: &mut dyn SessionBindings,
) -> TrailResult<DeviceId> {
    let filter = session_default(selector)?.unwrap_or(selector);
    if let Ok(canonical) = DeviceId::parse(filter) {
        return Ok(canonical);
    }
    match resolve_operable_device(
        selector,
        DeviceSelectionScope::Started,
        devices,
        references,
        bindings,
    ) {
        Err(error)
            if matches!(
                error.code,
                TrailErrorCode::DeviceNotFound | TrailErrorCode::DeviceNotReady
            ) =>
        {
            resolve_operable_device(
                selector,
                DeviceSelectionScope::Discovered,
                devices,
                references,
                bindings,
            )
        }
        result => result,
    }
}

#[cfg(test)]
mod tests {
    use DeviceObservedState::{Started, Stopped, Unavailable};

    use super::*;
    use crate::testing::*;

    #[derive(Default)]
    struct Catalog {
        devices: Vec<DeviceDescriptor>,
        bindings: HashMap<String, DeviceId>,
    }

    impl Catalog {
        fn resolve(&mut self, selector: &str) -> Result<DeviceDescriptor, TrailError> {
            resolve_device_selector(
                selector,
                DeviceSelectionScope::Started,
                &self.devices,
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
    fn command_option_has_precedence_over_environment_and_discovery() {
        let option = id(IosSimulator, "option");

        let selection = DeviceSelector::select_ids(
            Some(option.clone()),
            Some(id(IosSimulator, "environment")),
            &[],
        )
        .unwrap();

        assert_eq!(selection.device_id, option);
        assert_eq!(selection.source, DeviceSelectionSource::CommandOption);
    }

    #[test]
    fn process_environment_has_precedence_over_inferred_discovery() {
        let environment = id(IosSimulator, "environment");

        let selection = DeviceSelector::select_ids(None, Some(environment.clone()), &[]).unwrap();

        assert_eq!(selection.device_id, environment);
        assert_eq!(selection.source, DeviceSelectionSource::ProcessEnvironment);
    }

    #[test]
    fn the_sole_started_device_is_inferred() {
        let devices = [
            device(IosSimulator, "stopped", "stopped", Stopped),
            simulator("started", "started"),
        ];

        let selection = DeviceSelector::select_ids(None, None, &devices).unwrap();

        assert_eq!(selection.device_id, id(IosSimulator, "started"));
        assert_eq!(selection.source, DeviceSelectionSource::SoleStartedDevice);
    }

    #[test]
    fn no_started_device_is_a_typed_absence() {
        let devices = [device(IosSimulator, "stopped", "stopped", Stopped)];

        let error = DeviceSelector::select_ids(None, None, &devices).unwrap_err();

        assert_eq!(error.code, TrailErrorCode::DeviceNotFound);
        assert_eq!(details(&error), [("candidateCount", "0")]);
    }

    #[test]
    fn multiple_started_devices_produce_sorted_ambiguity_details() {
        let devices = [simulator("B", "B"), simulator("A", "A")];

        let error = DeviceSelector::select_ids(None, None, &devices).unwrap_err();

        assert_eq!(error.code, TrailErrorCode::DeviceAmbiguous);
        assert_eq!(
            details(&error),
            [
                ("candidate", "ios-simulator:A"),
                ("candidate", "ios-simulator:B")
            ]
        );
    }

    #[test]
    fn selection_precedence_is_option_environment_sole_started() {
        let devices = [
            simulator("ios", "iPhone 17"),
            device(AndroidEmulator, "android", "Pixel 9", Started),
        ];

        let option = DeviceSelector::select(Some("ios"), Some("android"), &devices).unwrap();
        assert_eq!(option.device_id, id(IosSimulator, "ios"));
        assert_eq!(option.source, DeviceSelectionSource::CommandOption);

        let environment = DeviceSelector::select(None, Some("android"), &devices).unwrap();
        assert_eq!(environment.device_id, id(AndroidEmulator, "android"));
        assert_eq!(
            environment.source,
            DeviceSelectionSource::ProcessEnvironment
        );

        let sole = DeviceSelector::select(None, None, &devices[..1]).unwrap();
        assert_eq!(sole.device_id, id(IosSimulator, "ios"));
        assert_eq!(sole.source, DeviceSelectionSource::SoleStartedDevice);
    }

    #[test]
    fn canonical_short_name_platform_and_automatic_selectors_resolve() {
        let only = simulator("only", "iPhone 17");
        let mut catalog = Catalog {
            devices: vec![only.clone()],
            ..Catalog::default()
        };
        let reference = DeviceReferenceCatalog::default()
            .references(&catalog.devices)
            .unwrap()[&id(IosSimulator, "only")]
            .clone();

        for selector in [
            only.device_id.as_str(),
            &reference[..4],
            &only.name,
            "ios",
            AUTOMATIC_SELECTOR,
        ] {
            assert_eq!(catalog.resolve(selector).as_ref(), Ok(&only), "{selector}");
        }
    }

    #[test]
    fn automatic_selector_errors_name_their_source() {
        let mut catalog = Catalog::default();
        let none = catalog.resolve(AUTOMATIC_SELECTOR).unwrap_err();
        assert_eq!(none.code, TrailErrorCode::DeviceNotFound);
        assert_eq!(details(&none), [("selectionSource", "sole_started")]);

        catalog.devices = vec![simulator("a", "A"), simulator("b", "B")];
        let several = catalog.resolve(AUTOMATIC_SELECTOR).unwrap_err();
        assert_eq!(several.code, TrailErrorCode::DeviceAmbiguous);
        assert_eq!(
            details(&several),
            [("selectionSource", "sole_started"), ("candidateCount", "2")]
        );
    }

    #[test]
    fn session_selectors_are_parsed_strictly() {
        assert_eq!(session_default("@started"), Ok(None));
        assert_eq!(
            session_default("@session:one:ios-simulator:a"),
            Ok(Some("ios-simulator:a"))
        );
        for selector in [
            "@session:",
            "@session:one",
            "@session:one:",
            "@session::@started",
            "@session:one:@session:two:ios",
        ] {
            let error = session_default(selector).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument, "{selector}");
            assert!(error.details.is_empty());
        }
    }

    #[test]
    fn two_clients_keep_independent_defaults_through_overrides_and_disconnection() {
        let a = simulator("a", "First");
        let b = simulator("b", "Second");
        let mut catalog = Catalog {
            devices: vec![a.clone()],
            ..Catalog::default()
        };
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

        let defaults = [
            "@session:one:@started",
            "@session:two:Phone",
            "@session:three:ios",
        ];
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

    #[test]
    fn a_disconnected_device_is_only_found_to_be_forgotten() {
        let mut phone = device(
            IosDevice,
            "00008130-001A2B3C4D5E6F78",
            "Test iPhone",
            Unavailable,
        );
        phone.presence = Some(DevicePresence::Disconnected);
        let devices = [phone.clone()];
        let references = DeviceReferenceCatalog::default();
        let mut bindings = HashMap::new();

        for scope in [
            DeviceSelectionScope::Started,
            DeviceSelectionScope::Discovered,
        ] {
            let error = resolve_operable_device(
                phone.device_id.as_str(),
                scope,
                &devices,
                &references,
                &mut bindings,
            )
            .unwrap_err();
            assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
            assert!(details(&error).contains(&("reason", "disconnected")));
        }
        assert_eq!(
            resolve_known_device(
                phone.device_id.as_str(),
                &devices,
                &references,
                &mut bindings
            )
            .unwrap(),
            phone.device_id
        );
        // A name matches no started device, and says the device is there but disconnected.
        let error = resolve_operable_device(
            "Test iPhone",
            DeviceSelectionScope::Started,
            &devices,
            &references,
            &mut bindings,
        )
        .unwrap_err();
        assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
        assert!(details(&error).contains(&("reason", "disconnected")));
    }

    #[test]
    fn crash_queries_outlive_their_device_and_prefer_started_ones() {
        let devices = [
            simulator("on", "Phone"),
            device(IosSimulator, "off", "Phone", Stopped),
            device(IosSimulator, "other", "Other", Stopped),
        ];
        let references = DeviceReferenceCatalog::default();
        let mut bindings = HashMap::new();
        let mut resolve = |selector: &str| {
            resolve_crash_device(selector, &devices, &references, &mut bindings)
                .map(|found| found.to_string())
        };

        assert_eq!(
            resolve("@session:one:ios-simulator:deleted"),
            Ok("ios-simulator:deleted".to_owned())
        );
        assert_eq!(resolve("Phone"), Ok("ios-simulator:on".to_owned()));
        assert_eq!(resolve("Other"), Ok("ios-simulator:other".to_owned()));
    }
}
