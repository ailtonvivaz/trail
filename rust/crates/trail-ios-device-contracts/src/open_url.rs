//! The `openURL` wire of a physical iPhone: the CoreDevice app service's `launchapplication` feature
//! with `options.payloadURL = {relative: <url>}`. The device opens the URL in the named app (a custom
//! scheme reaches an already running app in the same process); a plain string for `payloadURL` is
//! refused ("dictionary required here"). Encoder only: the call goes through
//! `IosCoreDeviceInvoking`.

use plist::{Dictionary, Value};
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::IosDeviceInstalledApp;

pub struct IosDeviceOpenUrl;

impl IosDeviceOpenUrl {
    pub const SERVICE: &'static str = "com.apple.coredevice.appservice";
    pub const FEATURE: &'static str = "com.apple.coredevice.feature.launchapplication";
    pub const SAFARI_BUNDLE_IDENTIFIER: &'static str = "com.apple.mobilesafari";

    /// The app that receives the URL: the named one; Safari for http and https; otherwise the
    /// installed app that declares the scheme (`CFBundleURLSchemes`, read from the app list), the
    /// user's app over Apple's. A scheme several user apps declare goes through Safari, so iOS picks
    /// the app as it does for a tap on a link (the user confirms "Open in …?"). No app declaring it
    /// is `url_scheme_unhandled`.
    ///
    /// The outer error is the app list's own failure; the inner one is the unhandled scheme.
    pub async fn bundle_identifier<E, F>(
        url: &str,
        application: Option<&str>,
        installed: impl FnOnce() -> F,
    ) -> Result<TrailResult<String>, E>
    where
        F: Future<Output = Result<Vec<IosDeviceInstalledApp>, E>>,
    {
        if let Some(application) = application.filter(|application| !application.is_empty()) {
            return Ok(Ok(application.to_owned()));
        }
        let scheme = scheme(url);
        if scheme == "http" || scheme == "https" {
            return Ok(Ok(Self::SAFARI_BUNDLE_IDENTIFIER.to_owned()));
        }
        let mut declaring = installed().await?;
        declaring.retain(|app| app.url_schemes.iter().flatten().any(|declared| declared.to_lowercase() == scheme));
        if declaring.iter().any(|app| !app.is_first_party) {
            declaring.retain(|app| !app.is_first_party);
        }
        Ok(match declaring.as_slice() {
            [app] => Ok(app.bundle_identifier.clone()),
            [] => Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("No installed app opens {scheme}: links. Install the app that handles them."),
            )
            .detail("reason", "url_scheme_unhandled")
            .detail("field", "url")),
            _ => Ok(Self::SAFARI_BUNDLE_IDENTIFIER.to_owned()),
        })
    }

    /// The input plist (XML) of the invocation. The launch options are the usual ones, plus
    /// `payloadURL`.
    pub fn input(bundle_identifier: &str, url: &str) -> Result<Vec<u8>, plist::Error> {
        fn dictionary<const N: usize>(entries: [(&str, Value); N]) -> Value {
            Value::Dictionary(entries.into_iter().map(|(key, value)| (key.to_owned(), value)).collect())
        }
        fn xml(value: &Value) -> Result<Vec<u8>, plist::Error> {
            let mut data = Vec::new();
            value.to_writer_xml(&mut data)?;
            Ok(data)
        }
        // Required by iOS 27 ("Expected to find key platformSpecificOptions"): an XML plist of an
        // empty dictionary, as the library's own launch sends it.
        let platform_options = xml(&Value::Dictionary(Dictionary::new()))?;
        xml(&dictionary([
            (
                "applicationSpecifier",
                dictionary([("bundleIdentifier", dictionary([("_0", Value::String(bundle_identifier.into()))]))]),
            ),
            (
                "options",
                dictionary([
                    ("arguments", Value::Array(Vec::new())),
                    ("environmentVariables", Value::Dictionary(Dictionary::new())),
                    ("standardIOUsesPseudoterminals", Value::Boolean(true)),
                    ("startStopped", Value::Boolean(false)),
                    ("terminateExisting", Value::Boolean(false)),
                    ("user", dictionary([("active", Value::Boolean(true))])),
                    ("payloadURL", dictionary([("relative", Value::String(url.into()))])),
                    ("platformSpecificOptions", Value::Data(platform_options)),
                ]),
            ),
            ("standardIOIdentifiers", Value::Dictionary(Dictionary::new())),
        ]))
    }
}

/// The URL's scheme in lowercase; empty when it has none.
fn scheme(url: &str) -> String {
    match url.split_once(':') {
        Some((scheme, _))
            if scheme.starts_with(|first: char| first.is_ascii_alphabetic())
                && scheme.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.')) =>
        {
            scheme.to_ascii_lowercase()
        }
        _ => String::new(),
    }
}
