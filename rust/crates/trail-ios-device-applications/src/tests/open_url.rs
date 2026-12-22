use plist::Value;
use trail_base::TrailErrorCode;
use trail_ios_device_contracts::IosDeviceInstalledApp;

use super::fake_services::{Call, Script};
use super::provider::{Harness, Setup, harness};
use super::reason;

/// The bundle identifier the single `openURL` invocation was sent to.
fn opened_in(harness: &Harness) -> Option<String> {
    let input = harness.fake.invoke_inputs().into_iter().next()?;
    let value = Value::from_reader(std::io::Cursor::new(input)).ok()?;
    value
        .as_dictionary()?
        .get("applicationSpecifier")?
        .as_dictionary()?
        .get("bundleIdentifier")?
        .as_dictionary()?
        .get("_0")?
        .as_string()
        .map(str::to_owned)
}

fn declaring(apps: &[(&str, &str, bool)]) -> Harness {
    let apps = apps
        .iter()
        .map(|(id, scheme, first_party)| {
            let mut app = IosDeviceInstalledApp::new(*id, *id, format!("/{id}.app"));
            app.is_first_party = *first_party;
            app.url_schemes = Some(vec![(*scheme).to_owned()]);
            app
        })
        .collect();
    harness(Script { apps, ..Script::default() })
}

#[tokio::test]
async fn https_without_an_application_opens_in_safari() {
    let harness = Setup::default().harness();
    harness.provider.open_url("https://example.com", None).await.unwrap();
    assert_eq!(
        harness.fake.calls(),
        [Call::Invoke {
            service: "com.apple.coredevice.appservice".into(),
            feature: Some("com.apple.coredevice.feature.launchapplication".into()),
            action: None,
        }]
    );
    assert_eq!(opened_in(&harness).as_deref(), Some("com.apple.mobilesafari"));
}

#[tokio::test]
async fn a_custom_scheme_without_an_application_opens_in_the_app_that_declares_it() {
    let harness = declaring(&[("com.example.app", "exampleapp", false), ("com.other", "other", false)]);
    harness.provider.open_url("exampleapp://home", None).await.unwrap();
    assert_eq!(opened_in(&harness).as_deref(), Some("com.example.app"));
}

#[tokio::test]
async fn a_scheme_a_user_app_and_an_apple_app_declare_goes_to_the_user_app() {
    let harness = declaring(&[("com.apple.x", "exampleapp", true), ("com.example.app", "exampleapp", false)]);
    harness.provider.open_url("exampleapp://home", None).await.unwrap();
    assert_eq!(opened_in(&harness).as_deref(), Some("com.example.app"));
}

#[tokio::test]
async fn a_scheme_no_app_declares_is_invalid_argument_and_nothing_is_launched() {
    let harness = declaring(&[("com.other", "other", false)]);
    let error = harness.provider.open_url("exampleapp://home", None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(reason(&error), Some("url_scheme_unhandled"));
    assert!(harness.fake.invoke_inputs().is_empty());
}

#[tokio::test]
async fn a_scheme_several_user_apps_declare_goes_through_safari() {
    let harness = declaring(&[("a.one", "exampleapp", false), ("b.two", "exampleapp", false)]);
    harness.provider.open_url("exampleapp://home", None).await.unwrap();
    assert_eq!(opened_in(&harness).as_deref(), Some("com.apple.mobilesafari"));
}

#[tokio::test]
async fn with_an_application_that_bundle_receives_the_url() {
    let harness = Setup::default().harness();
    harness.provider.open_url("exampleapp://home", Some("com.example.app")).await.unwrap();
    assert_eq!(opened_in(&harness).as_deref(), Some("com.example.app"));
}
