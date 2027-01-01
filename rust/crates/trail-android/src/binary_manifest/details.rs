//! App information for a build that runs without an Android package manager.

use super::{AndroidBinaryManifest, AndroidBinaryManifestFacts, Element, elements};
use crate::application_provider::BrowserIntentFilter;
use trail_application::{ApplicationBuildType, ApplicationDetails, InstalledApplication};

impl AndroidBinaryManifestFacts {
    pub(crate) fn non_debug_build_type(&self) -> ApplicationBuildType {
        if self.profileable_by_shell { ApplicationBuildType::Profile } else { ApplicationBuildType::Release }
    }
}

impl AndroidBinaryManifest {
    /// Bind what the file declares to the package that was actually opened. Resource references
    /// that require a device configuration stay absent rather than leaking a resource number.
    pub fn application_details(data: &[u8], application: InstalledApplication) -> Option<ApplicationDetails> {
        build_details(&elements(data, true)?, application)
    }
}

fn build_details(elements: &[Element], mut application: InstalledApplication) -> Option<ApplicationDetails> {
    let (manifest, children) = elements.split_first()?;
    if manifest.depth != 0
        || manifest.name != "manifest"
        || manifest.strings.get("package")? != &application.application_id
        || children.iter().any(|child| child.depth == 0)
    {
        return None;
    }
    let mut applications = children.iter().filter(|e| e.depth == 1 && e.name == "application");
    let app = applications.next()?;
    if applications.next().is_some() {
        return None;
    }
    application.version = manifest.strings.get("versionName").filter(|v| !v.is_empty()).cloned();
    application.build = version_code(manifest);
    let facts = AndroidBinaryManifest::build_facts(elements);
    let mut details = ApplicationDetails::new(application);
    details.build_type = Some(if app.booleans.get("debuggable") == Some(&true) {
        ApplicationBuildType::Debug
    } else {
        facts.non_debug_build_type()
    });
    let sdk = |v: i64| (v > 0).then(|| v.to_string());
    details.compile_sdk_version = facts.compile_sdk_version.and_then(sdk);
    if let Some(uses) = children.iter().find(|e| e.depth == 1 && e.name == "uses-sdk") {
        details.minimum_os_version = uses.integers.get("minSdkVersion").copied().and_then(sdk);
        details.target_sdk_version = uses.integers.get("targetSdkVersion").copied().and_then(sdk);
    }
    declared_links(children, &mut details);
    Some(details.normalized())
}

fn version_code(manifest: &Element) -> Option<String> {
    let low = i32::try_from(*manifest.integers.get("versionCode")?).ok()?.cast_unsigned();
    let high = *manifest.integers.get("versionCodeMajor").unwrap_or(&0);
    let high = u32::try_from(high).ok()?;
    Some(((u64::from(high) << 32) | u64::from(low)).to_string())
}

fn declared_links(children: &[Element], details: &mut ApplicationDetails) {
    // Limit work even if a small manifest repeats the same string pool entries in many filters.
    const MAX_LINK_PARTS: usize = 512;
    let mut remaining = MAX_LINK_PARTS;
    let mut filter = BrowserIntentFilter::default();
    let mut in_app = false;
    let mut external = false;
    let mut collecting = false;
    for child in children {
        if child.depth <= 3 {
            filter.finish(&mut details.url_schemes, &mut details.link_domains);
            collecting = false;
        }
        let enabled = child.booleans.get("enabled") != Some(&false);
        match (child.depth, child.name.as_str()) {
            (1, name) => {
                in_app = enabled && name == "application";
                external = false;
            }
            (2, name) => {
                external = in_app
                    && enabled
                    && matches!(name, "activity" | "activity-alias")
                    && child.booleans.get("exported") != Some(&false);
            }
            (3, "intent-filter") => collecting = external,
            (4, "category") if collecting => {
                if child.strings.get("name").is_some_and(|c| c == "android.intent.category.BROWSABLE") {
                    filter.browsable = true;
                }
            }
            (4, "data") if collecting => {
                if remaining == 0 {
                    break;
                }
                remaining -= 1;
                if let Some(scheme) = child.strings.get("scheme").filter(|s| {
                    s.starts_with(|c: char| c.is_ascii_alphabetic())
                        && s.bytes().all(|c| c.is_ascii_alphanumeric() || b"+.-".contains(&c))
                }) {
                    filter.schemes.push(scheme.clone());
                }
                if let Some(host) = child.strings.get("host").filter(|h| {
                    !h.is_empty() && h.bytes().all(|c| c.is_ascii_alphanumeric() || b"-._:*[]".contains(&c))
                }) {
                    filter.hosts.push(host.clone());
                }
            }
            _ => {}
        }
    }
    filter.finish(&mut details.url_schemes, &mut details.link_domains);
}

#[cfg(test)]
mod instance_tests {
    use super::*;

    fn entry(depth: usize, name: &str, attributes: &[(&str, &str)]) -> Element {
        Element {
            name: name.into(),
            depth,
            strings: attributes.iter().map(|(k, v)| ((*k).into(), (*v).into())).collect(),
            ..Element::default()
        }
    }

    fn installed(id: &str) -> InstalledApplication {
        InstalledApplication::new(id, "Example App", false, None, None, None).unwrap()
    }

    #[test]
    fn build_facts_belong_to_the_open_package() {
        let mut manifest = entry(0, "manifest", &[("package", "com.example.app"), ("versionName", "2.1")]);
        manifest.integers =
            [("versionCode".into(), 9), ("versionCodeMajor".into(), 1), ("compileSdkVersion".into(), 36)].into();
        let mut sdk = entry(1, "uses-sdk", &[]);
        sdk.integers = [("minSdkVersion".into(), 24), ("targetSdkVersion".into(), 35)].into();
        let mut app = entry(1, "application", &[]);
        app.booleans.insert("debuggable".into(), true);
        let elements = [manifest, sdk, app];
        let details = build_details(&elements, installed("com.example.app")).unwrap();
        assert_eq!(details.application.version.as_deref(), Some("2.1"));
        assert_eq!(details.application.build.as_deref(), Some("4294967305"));
        assert_eq!(details.build_type, Some(ApplicationBuildType::Debug));
        assert_eq!(details.minimum_os_version.as_deref(), Some("24"));
        assert_eq!(details.target_sdk_version.as_deref(), Some("35"));
        assert_eq!(details.compile_sdk_version.as_deref(), Some("36"));
        assert!(build_details(&elements, installed("com.example.other")).is_none());
        assert!(AndroidBinaryManifest::application_details(&[0; 5], installed("com.example.app")).is_none());
    }

    #[test]
    fn links_do_not_cross_intent_filters_or_private_activities() {
        let browsable = || entry(4, "category", &[("name", "android.intent.category.BROWSABLE")]);
        let filter = || entry(3, "intent-filter", &[]);
        let scheme = |s: &str| entry(4, "data", &[("scheme", s)]);
        let mut private = entry(2, "activity", &[]);
        private.booleans.insert("exported".into(), false);
        let elements = [
            entry(0, "manifest", &[("package", "com.example.app")]),
            entry(1, "application", &[]),
            entry(2, "activity-alias", &[]),
            filter(),
            scheme("exampleapp"),
            browsable(),
            filter(),
            scheme("internal"),
            filter(),
            browsable(),
            scheme("https"),
            entry(4, "data", &[("host", "example.com")]),
            private,
            filter(),
            browsable(),
            scheme("private"),
            entry(2, "service", &[]),
            filter(),
            browsable(),
            scheme("service"),
        ];
        let details = build_details(&elements, installed("com.example.app")).unwrap();
        assert_eq!(details.url_schemes, ["exampleapp"]);
        assert_eq!(details.link_domains, ["example.com"]);
    }
}
