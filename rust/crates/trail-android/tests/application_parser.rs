//! What `dumpsys package` and `pm path` say about one application.

use std::time::SystemTime;

use jiff::tz::TimeZone;
use trail_android::AndroidApplicationParser;

fn instant(text: &str) -> SystemTime {
    SystemTime::from(text.parse::<jiff::Timestamp>().unwrap())
}

#[test]
fn reads_dates_minimum_sdk_and_the_debuggable_flag_from_the_first_package_block() {
    let dump = [
        "Packages:",
        "  Package [com.example.app] (8d2f1a0):",
        "    userId=10190",
        "    versionCode=12 minSdk=24 targetSdk=35",
        "    versionName=1.4.0",
        "    codePath=/data/app/~~abc==/com.example.app-xyz==",
        "    pkgFlags=[ DEBUGGABLE HAS_CODE ALLOW_CLEAR_USER_DATA ALLOW_BACKUP ]",
        "    firstInstallTime=2026-11-07 13:22:01",
        "    lastUpdateTime=2026-11-18 09:05:44",
        "Hidden system packages:",
        "  Package [com.example.app] (1111):",
        "    versionCode=1 minSdk=21 targetSdk=30",
        "    firstInstallTime=2020-01-01 00:00:00",
    ]
    .join("\n");

    let details = AndroidApplicationParser::package_details(&dump, &TimeZone::UTC);

    assert_eq!(details.min_sdk.as_deref(), Some("24"));
    assert_eq!(details.target_sdk.as_deref(), Some("35"));
    assert_eq!(details.debuggable, Some(true));
    assert_eq!(details.first_install_time, Some(instant("2026-11-07T13:22:01Z")));
    assert_eq!(details.last_update_time, Some(instant("2026-11-18T09:05:44Z")));
}

#[test]
fn a_release_build_is_not_debuggable() {
    let details = AndroidApplicationParser::package_details(
        "  Package [com.example] (1):\n    pkgFlags=[ HAS_CODE ALLOW_CLEAR_USER_DATA ]",
        &TimeZone::UTC,
    );

    assert_eq!(details.debuggable, Some(false));
}

#[test]
fn lists_the_base_apk_first_then_the_splits() {
    let paths = AndroidApplicationParser::apk_paths(
        "package:/data/app/~~a==/p-b==/split_config.arm64_v8a.apk\n\
         package:/data/app/~~a==/p-b==/base.apk\n\
         package:/data/app/~~a==/p-b==/split_config.xxhdpi.apk",
    );

    assert_eq!(paths.first().map(String::as_str), Some("/data/app/~~a==/p-b==/base.apk"));
    assert_eq!(paths.len(), 3);
}

#[test]
fn reads_version_build_and_system_flag_from_the_package_block() {
    let dump = [
        "Packages:",
        "  Package [com.android.chrome] (1):",
        "    versionCode=6099 minSdk=29 targetSdk=35",
        "    versionName=130.0 beta",
        "    pkgFlags=[ SYSTEM HAS_CODE ALLOW_CLEAR_USER_DATA ]",
    ]
    .join("\n");

    let details = AndroidApplicationParser::package_details(&dump, &TimeZone::UTC);

    assert_eq!(details.version_name.as_deref(), Some("130.0 beta"));
    assert_eq!(details.version_code.as_deref(), Some("6099"));
    assert!(details.is_system);
    assert_eq!(details.debuggable, Some(false));
}

#[test]
fn declared_links_are_browsable_custom_schemes_and_hosts_of_browsable_web_filters() {
    // The shape of `dumpsys package` for an app on API 36 (trimmed).
    let dump = r#"Activity Resolver Table:
  Schemes:
      exampleapp:
        2520fac com.example.app/.MainActivity filter 5878c7b
          Action: "android.intent.action.VIEW"
          Category: "android.intent.category.DEFAULT"
          Category: "android.intent.category.BROWSABLE"
          Scheme: "exampleapp"
      https:
        2520fac com.example.app/.MainActivity filter 8bf4475
          Action: "android.intent.action.VIEW"
          Category: "android.intent.category.BROWSABLE"
          Scheme: "https"
          Authority: "links.example.com": -1
          AutoVerify=true
      internal:
        1 com.example.app/.Hidden filter 1
          Action: "android.intent.action.VIEW"
          Scheme: "internal"

  Non-Data Actions:
      android.intent.action.MAIN:
        2520fac com.example.app/.MainActivity filter 7c9fc0a
          Action: "android.intent.action.MAIN"

Receiver Resolver Table:
  Schemes:
      receiver:
        1 com.example.app/.Receiver filter 2
          Category: "android.intent.category.BROWSABLE"
          Scheme: "receiver""#;

    let (schemes, domains) = AndroidApplicationParser::declared_links(dump);

    assert_eq!(schemes, ["exampleapp"]);
    assert_eq!(domains, ["links.example.com"]);
}
