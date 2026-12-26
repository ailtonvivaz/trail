use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_tools::{PermissionKind, PermissionStatus, PermissionsToolProvider, ToolCapabilityStatus};

use super::support::{BOOT, FakeAdb, OTHER_BOOT, Session, exit, on_device, output, provider, toolbox};
use crate::{AndroidRuntimePermission, AndroidRuntimePermissionParser};

const APP: &str = "com.example.app.activities";

const SAMPLE: &str = "    install permissions:
      android.permission.INTERNET: granted=true
      runtime permissions:
        android.permission.READ_CALENDAR: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.POST_NOTIFICATIONS: granted=true, flags=[ USER_SET|USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.ACCESS_FINE_LOCATION: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.ACCESS_COARSE_LOCATION: granted=false, flags=[ USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.CAMERA: granted=false, flags=[ USER_FIXED|USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED]
        android.permission.RECORD_AUDIO: granted=false, flags=[]
        com.example.permission.FUTURE: granted=true, flags=[ USER_SET]
    enabledComponents:";

const UNKNOWN_ONLY: &str = "    runtime permissions:
      com.example.permission.FUTURE_GRANTED: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_DENIED: granted=false, flags=[ USER_FIXED]
    enabledComponents:";

const CAMERA_AND_UNKNOWN: &str = "    runtime permissions:
      android.permission.CAMERA: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_GRANTED: granted=true, flags=[ USER_SET]
      com.example.permission.FUTURE_DENIED: granted=false, flags=[ USER_FIXED]
    enabledComponents:";

const CAMERA_AND_MICROPHONE: &str = "  runtime permissions:
    android.permission.CAMERA: granted=true, flags=[USER_SET]
    android.permission.RECORD_AUDIO: granted=true, flags=[USER_SET]
  enabledComponents:";

fn camera(granted: bool, flags: &str) -> String {
    format!(
        "  runtime permissions:\n    android.permission.CAMERA: granted={granted}, flags=[{flags}]\n  enabledComponents:"
    )
}

fn location(fine: bool, coarse: bool, background: bool) -> String {
    format!(
        "  runtime permissions:
    android.permission.ACCESS_FINE_LOCATION: granted={fine}, flags=[USER_SET]
    android.permission.ACCESS_COARSE_LOCATION: granted={coarse}, flags=[USER_SET]
    android.permission.ACCESS_BACKGROUND_LOCATION: granted={background}, flags=[USER_SET]
  enabledComponents:"
    )
}

/// An adb whose `dumpsys package` answers these, the last one staying.
fn adb_with(dumps: &[&str]) -> Arc<FakeAdb> {
    let adb = FakeAdb::new();
    adb.script(on_device(&["shell", "dumpsys", "package", APP]), dumps.iter().map(|dump| output(dump)));
    adb
}

fn pm(words: &[&str]) -> Vec<String> {
    on_device(&[&["shell", "pm", words[0], "--user", "0", APP], &words[1..]].concat())
}

#[test]
fn discovery_exposes_best_effort_reset_without_degrading_list_or_set() {
    let permissions = provider(FakeAdb::new()).permissions_capability();

    assert_eq!(permissions.status, ToolCapabilityStatus::Degraded);
    let operations: Vec<_> =
        permissions.operations.iter().map(|operation| (operation.id.as_str(), operation.status)).collect();
    use ToolCapabilityStatus::{Degraded, Ready};
    assert_eq!(operations, [("list", Ready), ("reset", Degraded), ("set", Ready)]);
    let code = Some("android_permissions_reset_best_effort");
    assert_eq!(permissions.operations[1].diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()), code);
    assert_eq!(permissions.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()), code);
}

#[test]
fn the_parser_stays_inside_runtime_permissions_and_keeps_the_first_users_catalog() {
    let parsed = AndroidRuntimePermissionParser.parse(&format!("{SAMPLE}{SAMPLE}"));

    assert_eq!(parsed.len(), 7);
    assert_eq!(
        parsed[0],
        AndroidRuntimePermission::new(
            "android.permission.READ_CALENDAR",
            false,
            " USER_SENSITIVE_WHEN_GRANTED|USER_SENSITIVE_WHEN_DENIED",
        )
    );
    assert!(!parsed.iter().any(|permission| permission.name == "android.permission.INTERNET"));
}

#[test]
fn native_permission_groups_fold_to_one_status() {
    use PermissionKind::{Camera, Contacts, Location};
    use PermissionStatus::{Denied, Granted, GrantedAlways, GrantedApproximate, Mixed, NotDetermined};
    let of = |permissions: &[(&str, bool, &str)]| -> Vec<AndroidRuntimePermission> {
        permissions
            .iter()
            .map(|(suffix, granted, flags)| {
                AndroidRuntimePermission::new(format!("android.permission.{suffix}"), *granted, *flags)
            })
            .collect()
    };
    let fine = "ACCESS_FINE_LOCATION";
    let coarse = "ACCESS_COARSE_LOCATION";
    let background = "ACCESS_BACKGROUND_LOCATION";
    let cases = [
        (Camera, of(&[("CAMERA", true, "USER_SET")]), Granted),
        (Camera, of(&[("CAMERA", false, "USER_FIXED")]), Denied),
        (Camera, of(&[("CAMERA", false, "")]), NotDetermined),
        (Location, of(&[(fine, false, "USER_SET"), (coarse, true, "USER_SET")]), GrantedApproximate),
        (Location, of(&[(fine, true, "USER_SET"), (coarse, true, "USER_SET")]), Granted),
        (
            Location,
            of(&[(fine, true, "USER_SET"), (coarse, true, "USER_SET"), (background, true, "USER_SET")]),
            GrantedAlways,
        ),
        (Contacts, of(&[("READ_CONTACTS", true, "USER_SET"), ("WRITE_CONTACTS", false, "")]), Mixed),
        (Contacts, of(&[("READ_CONTACTS", false, "USER_SET"), ("WRITE_CONTACTS", false, "")]), Denied),
    ];

    for (kind, permissions, expected) in cases {
        assert_eq!(AndroidRuntimePermissionParser::fold(kind, &permissions), expected, "{permissions:?}");
    }
}

#[tokio::test]
async fn list_reads_dumpsys_package_and_publishes_a_folded_catalog() {
    let adb = adb_with(&[SAMPLE]);
    let session = Session::open().await;

    let payload = provider(adb.clone()).list_permissions(APP, &session.context()).await.unwrap();

    let of = |kind| payload.permissions.iter().find(|permission| permission.kind == kind).unwrap();
    use PermissionStatus::{Denied, Granted, GrantedApproximate, NotDetermined};
    assert_eq!(of(PermissionKind::Camera).status, Denied);
    assert_eq!(of(PermissionKind::Camera).settable_statuses, [NotDetermined, Denied, Granted]);
    assert_eq!(of(PermissionKind::Camera).native_identifiers, ["android.permission.CAMERA"]);
    assert_eq!(of(PermissionKind::Location).status, NotDetermined);
    assert_eq!(of(PermissionKind::Location).settable_statuses, [NotDetermined, Denied, GrantedApproximate, Granted]);
    assert!(of(PermissionKind::Unknown).settable_statuses.is_empty());
    assert!(of(PermissionKind::Unknown).note.is_some());
    assert_eq!(adb.count(&on_device(&["shell", "dumpsys", "package", APP])), 1);
}

#[tokio::test]
async fn unknown_native_permissions_stay_independent_read_only_entries() {
    let session = Session::open().await;
    let toolbox = toolbox(provider(adb_with(&[UNKNOWN_ONLY])));

    let result = toolbox.list_permissions(APP, session.handle.access()).await.unwrap();

    let unknown: Vec<_> = result
        .permissions
        .iter()
        .map(|permission| {
            assert_eq!(permission.kind, PermissionKind::Unknown);
            assert!(permission.settable_statuses.is_empty());
            (permission.native_identifiers.join(","), permission.status)
        })
        .collect();
    assert_eq!(
        unknown,
        [
            ("com.example.permission.FUTURE_DENIED".to_owned(), PermissionStatus::Denied),
            ("com.example.permission.FUTURE_GRANTED".to_owned(), PermissionStatus::Granted),
        ]
    );
}

const FRESH_INSTALL: &str = "    versionCode=1 minSdk=26 targetSdk=35
    requested permissions:
      android.permission.INTERNET
      android.permission.ACCESS_FINE_LOCATION
      android.permission.ACCESS_COARSE_LOCATION
      android.permission.ACCESS_BACKGROUND_LOCATION
      android.permission.CAMERA
      android.permission.READ_MEDIA_IMAGES
    install permissions:
      android.permission.INTERNET: granted=true
    User 0: installed=true
      runtime permissions:
        android.permission.ACCESS_BACKGROUND_LOCATION: granted=false, flags=[ RESTRICTION_INSTALLER_EXEMPT]";

#[tokio::test]
async fn fresh_install_includes_only_requested_runtime_permissions_available_on_the_device() {
    let adb = adb_with(&[FRESH_INSTALL]);
    adb.script(
        on_device(&["shell", "pm", "list", "permissions", "-d", "-g"]),
        [output(
            "Dangerous Permissions:

group:android.permission-group.CAMERA
  permission:android.permission.CAMERA

group:android.permission-group.LOCATION
  permission:android.permission.ACCESS_FINE_LOCATION
  permission:android.permission.ACCESS_COARSE_LOCATION
  permission:android.permission.ACCESS_BACKGROUND_LOCATION

group:android.permission-group.MICROPHONE
  permission:android.permission.RECORD_AUDIO",
        )],
    );
    let session = Session::open().await;
    let payload = provider(adb).list_permissions(APP, &session.context()).await.unwrap();

    assert_eq!(payload.permissions.len(), 2);
    let of = |kind| payload.permissions.iter().find(|permission| permission.kind == kind).unwrap();
    assert_eq!(of(PermissionKind::Camera).status, PermissionStatus::NotDetermined);
    let location = of(PermissionKind::Location);
    assert_eq!(location.native_identifiers.len(), 3);
    assert!(location.settable_statuses.contains(&PermissionStatus::GrantedApproximate));
}

#[tokio::test]
async fn fresh_install_can_grant_a_camera_with_no_runtime_entry() {
    let declared = "    versionCode=1 targetSdk=35
    requested permissions:
      android.permission.CAMERA
    install permissions:
      android.permission.INTERNET: granted=true";
    let after = format!("{declared}\n{}", camera(true, "USER_SET"));
    let adb = adb_with(&[declared, &after]);
    let list = on_device(&["shell", "pm", "list", "permissions", "-d", "-g"]);
    adb.script(list.clone(), [output("permission:android.permission.CAMERA\n")]);
    let session = Session::open().await;

    let payload = provider(adb.clone())
        .set_permission(APP, PermissionKind::Camera, PermissionStatus::Granted, &session.context())
        .await
        .unwrap();

    assert_eq!(payload.permissions[0].status, PermissionStatus::Granted);
    assert_eq!(adb.count(&pm(&["grant", "android.permission.CAMERA"])), 1);
    assert_eq!(adb.count(&list), 1);
}

#[tokio::test]
async fn grant_runs_pm_grant_and_confirms_the_catalog() {
    let adb = adb_with(&[&camera(false, "USER_FIXED"), &camera(true, "USER_SET")]);
    let session = Session::open().await;

    let payload = provider(adb.clone())
        .set_permission(APP, PermissionKind::Camera, PermissionStatus::Granted, &session.context())
        .await
        .unwrap();

    assert_eq!(payload.permissions[0].status, PermissionStatus::Granted);
    assert_eq!(adb.count(&pm(&["grant", "android.permission.CAMERA"])), 1);
}

#[tokio::test]
async fn approximate_location_revokes_precise_and_grants_coarse() {
    let adb = adb_with(&[&location(false, false, false), &location(false, true, false)]);
    let session = Session::open().await;

    let payload = provider(adb.clone())
        .set_permission(APP, PermissionKind::Location, PermissionStatus::GrantedApproximate, &session.context())
        .await
        .unwrap();

    assert_eq!(adb.count(&pm(&["revoke", "android.permission.ACCESS_FINE_LOCATION"])), 1);
    assert_eq!(adb.count(&pm(&["grant", "android.permission.ACCESS_COARSE_LOCATION"])), 1);
    assert_eq!(payload.permissions[0].status, PermissionStatus::GrantedApproximate);
}

#[tokio::test]
async fn deny_revokes_and_marks_the_permission_user_fixed() {
    let adb = adb_with(&[&camera(true, "USER_SET"), &camera(false, "USER_FIXED")]);
    let session = Session::open().await;

    let payload = provider(adb.clone())
        .set_permission(APP, PermissionKind::Camera, PermissionStatus::Denied, &session.context())
        .await
        .unwrap();

    assert_eq!(adb.count(&pm(&["revoke", "android.permission.CAMERA"])), 1);
    assert_eq!(adb.count(&pm(&["set-permission-flags", "android.permission.CAMERA", "user-fixed"])), 1);
    assert_eq!(payload.permissions[0].status, PermissionStatus::Denied);
}

#[tokio::test]
async fn reset_continues_after_a_hard_restricted_permission_fails() {
    let adb = adb_with(&[CAMERA_AND_MICROPHONE]);
    adb.script(pm(&["revoke", "android.permission.CAMERA"]), [exit(1, "", "test command failure")]);
    let session = Session::open().await;

    provider(adb.clone()).reset_permissions(APP, &session.context()).await.unwrap();

    assert_eq!(adb.count(&pm(&["revoke", "android.permission.RECORD_AUDIO"])), 1);
    let clear = pm(&["clear-permission-flags", "android.permission.RECORD_AUDIO", "user-set", "user-fixed"]);
    assert_eq!(adb.count(&clear), 1);
}

#[tokio::test]
async fn reset_leaves_unmapped_runtime_permissions_untouched() {
    let adb = adb_with(&[CAMERA_AND_UNKNOWN]);
    let session = Session::open().await;

    provider(adb.clone()).reset_permissions(APP, &session.context()).await.unwrap();

    assert_eq!(adb.count(&pm(&["revoke", "android.permission.CAMERA"])), 1);
    let clear = pm(&["clear-permission-flags", "android.permission.CAMERA", "user-set", "user-fixed"]);
    assert_eq!(adb.count(&clear), 1);
    assert!(!adb.arguments().iter().any(|arguments| {
        arguments.iter().any(|word| word == "pm") && arguments.iter().any(|word| word.contains("FUTURE"))
    }));
}

#[tokio::test]
async fn set_refuses_unknown_permissions_without_a_mutation() {
    let adb = adb_with(&[UNKNOWN_ONLY]);
    let session = Session::open().await;

    let error = provider(adb.clone())
        .set_permission(APP, PermissionKind::Unknown, PermissionStatus::Granted, &session.context())
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert!(!adb.arguments().iter().any(|arguments| arguments.contains(&"pm".to_owned())));
}

#[tokio::test]
async fn a_total_mutation_failure_is_a_typed_unknown_outcome() {
    let adb = adb_with(&[&camera(false, "")]);
    adb.script(pm(&["grant", "android.permission.CAMERA"]), [exit(1, "", "test command failure")]);
    let session = Session::open().await;

    let error = provider(adb)
        .set_permission(APP, PermissionKind::Camera, PermissionStatus::Granted, &session.context())
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}

#[tokio::test]
async fn list_fails_closed_when_the_boot_identity_changes() {
    let adb = adb_with(&[SAMPLE]);
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let session = Session::open().await;

    let error = provider(adb).list_permissions(APP, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
}

#[tokio::test]
async fn an_unsafe_application_identity_is_refused_before_adb() {
    let adb = FakeAdb::new();
    let session = Session::open().await;

    let error = provider(adb.clone()).list_permissions("com.example; rm -rf /", &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert!(adb.arguments().is_empty());
}
