use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tempfile::TempDir;
use trail_base::{TrailErrorCode, TrailResult};
use trail_ios_toolchain::SimulatorCommand;
use trail_tools::{
    AppPermission, AppPermissionsResult, PermissionChangeImpact, PermissionContract, PermissionKind, PermissionStatus,
};

use crate::tests::support::{ScriptedExecutor, Session, configuration, exited, success, toolbox, words};
use crate::{IosSimulatorNotificationSettingsControlling, IosSimulatorToolsProvider};

const UDID: &str = "IOS-PERMISSIONS-TEST";
const BUNDLE: &str = "com.example.permissions";
const INFO: &str = r#"{"CFBundleDisplayName":"Permissions Sample","NSCameraUsageDescription":"Camera","NSPhotoLibraryUsageDescription":"Photos","NSLocationWhenInUseUsageDescription":"Location","NSHealthShareUsageDescription":"Health"}"#;

/// The Simulator's TCC rows and location authorization behind the host tools.
fn permission_executor(tcc: &[(&str, i64)], location: Option<i64>) -> Arc<ScriptedExecutor> {
    let mut tcc: BTreeMap<String, i64> = tcc.iter().map(|(service, value)| ((*service).to_owned(), *value)).collect();
    let mut location = location;
    ScriptedExecutor::new(move |command: &SimulatorCommand| {
        let arguments = &command.arguments;
        let has = |word: &str| arguments.iter().any(|a| a == word);
        if arguments.starts_with(&words(&["simctl", "get_app_container"])) {
            return Ok(success("/Applications/Permissions.app\n"));
        }
        if command.executable == "/usr/bin/plutil" && arguments.starts_with(&words(&["-convert", "json"])) {
            return Ok(success(INFO));
        }
        if command.executable == "/usr/bin/sqlite3" {
            let sql = arguments.last().unwrap();
            if sql.starts_with("SELECT") {
                let rows: Vec<String> = tcc.iter().map(|(service, value)| format!("{service}|{value}")).collect();
                return Ok(success(&rows.join("\n")));
            }
            if sql.starts_with("DELETE") {
                tcc.retain(|service, _| !sql.contains(service.as_str()));
            } else {
                for service in ["kTCCServiceCamera", "kTCCServicePhotos"] {
                    if sql.contains(service) {
                        let value = if sql.contains(",0,0,2,") {
                            0
                        } else if sql.contains(",0,3,2,") {
                            3
                        } else {
                            2
                        };
                        tcc.insert(service.to_owned(), value);
                    }
                }
            }
            return Ok(success(""));
        }
        if command.executable == "/usr/bin/plutil" && has("raw") && arguments.iter().any(|a| a.contains("locationd")) {
            return Ok(location.map_or_else(|| exited(1, "", "missing"), |value| success(&format!("{value}\n"))));
        }
        if arguments.starts_with(&words(&["simctl", "privacy"])) {
            if has("reset") {
                tcc.clear();
                location = None;
            } else if has("grant") {
                location = Some(if has("location-always") { 4 } else { 2 });
            } else if has("revoke") {
                location = Some(1);
            }
        }
        Ok(success(""))
    })
}

type Write = (PermissionStatus, String, String);

struct FakeNotificationSettings {
    status: Mutex<PermissionStatus>,
    writes: Mutex<Vec<Write>>,
}

impl FakeNotificationSettings {
    fn new(status: PermissionStatus) -> Arc<Self> {
        Arc::new(Self { status: Mutex::new(status), writes: Mutex::default() })
    }
}

#[async_trait]
impl IosSimulatorNotificationSettingsControlling for FakeNotificationSettings {
    async fn notification_status(&self, _: &str, _: &str) -> TrailResult<PermissionStatus> {
        Ok(*self.status.lock().unwrap())
    }

    async fn set_notification_status(
        &self,
        status: PermissionStatus,
        bundle_id: &str,
        display_name: &str,
        _: &str,
    ) -> TrailResult<PermissionStatus> {
        self.writes.lock().unwrap().push((status, bundle_id.to_owned(), display_name.to_owned()));
        *self.status.lock().unwrap() = status;
        Ok(status)
    }
}

fn provider(
    data: &TempDir,
    executor: Arc<ScriptedExecutor>,
    notifications: Arc<FakeNotificationSettings>,
) -> IosSimulatorToolsProvider {
    let mut provider =
        IosSimulatorToolsProvider::new(configuration(data.path(), "/usr/bin/xcrun-permissions-test"), executor);
    provider.notification_settings = notifications;
    provider
}

fn permission(result: &AppPermissionsResult, kind: PermissionKind) -> &AppPermission {
    result.permissions.iter().find(|permission| permission.kind == kind).unwrap()
}

#[tokio::test]
async fn declared_usage_keys_and_every_source_are_normalized() {
    let data = TempDir::new().unwrap();
    let executor = permission_executor(&[("kTCCServiceCamera", 2), ("kTCCServicePhotos", 3)], Some(4));
    let notifications = FakeNotificationSettings::new(PermissionStatus::NotDetermined);
    let toolbox = toolbox(provider(&data, executor, notifications));
    let session = Session::open(UDID).await;

    let result = toolbox.list_permissions(BUNDLE, &session.access()).await.unwrap();

    use PermissionKind as Kind;
    assert_eq!(
        result.permissions.iter().map(|permission| permission.kind).collect::<Vec<_>>(),
        [Kind::Camera, Kind::Health, Kind::Location, Kind::Notifications, Kind::Photos]
    );
    assert_eq!(permission(&result, Kind::Camera).status, PermissionStatus::Granted);
    assert_eq!(permission(&result, Kind::Photos).status, PermissionStatus::GrantedLimited);
    assert_eq!(permission(&result, Kind::Location).status, PermissionStatus::GrantedAlways);
    assert_eq!(permission(&result, Kind::Notifications).status, PermissionStatus::NotDetermined);
    let health = permission(&result, Kind::Health);
    assert_eq!(health.status, PermissionStatus::Unknown);
    assert!(health.settable_statuses.is_empty());
    assert_eq!(health.note.as_deref(), Some("Health is not controllable through TCC."));
    // A running app never re-reads TCC.db; only locationd changes reach it live.
    let impacts = |kind| permission(&result, kind).impacts.values().copied().collect::<Vec<_>>();
    assert!(impacts(Kind::Camera).iter().all(|impact| *impact == PermissionChangeImpact::AppRestart));
    assert!(impacts(Kind::Location).iter().all(|impact| *impact == PermissionChangeImpact::None));
}

#[tokio::test]
async fn tcc_and_notification_mutations_are_read_back() {
    let data = TempDir::new().unwrap();
    let executor = permission_executor(&[("kTCCServiceCamera", 2)], None);
    let notifications = FakeNotificationSettings::new(PermissionStatus::NotDetermined);
    let toolbox = toolbox(provider(&data, executor.clone(), notifications.clone()));
    let session = Session::open(UDID).await;

    let denied = toolbox
        .set_permission(BUNDLE, PermissionKind::Camera, PermissionStatus::Denied, &session.access())
        .await
        .unwrap();
    let granted = toolbox
        .set_permission(BUNDLE, PermissionKind::Notifications, PermissionStatus::Granted, &session.access())
        .await
        .unwrap();

    assert_eq!(permission(&denied.permissions, PermissionKind::Camera).status, PermissionStatus::Denied);
    assert_eq!(permission(&granted.permissions, PermissionKind::Notifications).status, PermissionStatus::Granted);
    assert!(executor.commands().iter().any(|command| {
        let last = command.arguments.last().unwrap();
        command.executable == "/usr/bin/sqlite3" && last.contains("kTCCServiceCamera") && last.contains("auth_value")
    }));
    // Notifications change live through BulletinBoard, never through the plist on disk.
    assert_eq!(
        *notifications.writes.lock().unwrap(),
        [(PermissionStatus::Granted, BUNDLE.to_owned(), "Permissions Sample".to_owned())]
    );
    assert!(!executor.commands().iter().any(|command| {
        command.arguments.iter().any(|a| a.contains("BulletinBoard")) || command.executable == "/usr/bin/chflags"
    }));
}

#[tokio::test]
async fn reset_clears_controllable_states_and_confirms_ask() {
    let data = TempDir::new().unwrap();
    let executor = permission_executor(&[("kTCCServiceCamera", 2), ("kTCCServicePhotos", 3)], Some(4));
    let notifications = FakeNotificationSettings::new(PermissionStatus::Granted);
    let toolbox = toolbox(provider(&data, executor.clone(), notifications.clone()));
    let session = Session::open(UDID).await;

    let result = toolbox.reset_permissions(BUNDLE, &session.access()).await.unwrap();

    assert!(
        result
            .permissions
            .permissions
            .iter()
            .filter(|permission| !permission.settable_statuses.is_empty())
            .all(|permission| permission.status == PermissionStatus::NotDetermined)
    );
    assert!(executor.arguments().contains(&words(&["simctl", "privacy", UDID, "reset", "all", BUNDLE])));
    let writes: Vec<PermissionStatus> = notifications.writes.lock().unwrap().iter().map(|write| write.0).collect();
    assert_eq!(writes, [PermissionStatus::NotDetermined]);
}

#[test]
fn unsafe_bundle_identifiers_are_rejected_before_native_work() {
    for value in ["", "com.example'; DELETE", "../Sample", "com.example/Trail"] {
        let error = PermissionContract::validate(value).unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.details.len(), 1);
        assert_eq!((error.details[0].key.as_str(), error.details[0].value.as_str()), ("field", "bundleId"));
    }
}
