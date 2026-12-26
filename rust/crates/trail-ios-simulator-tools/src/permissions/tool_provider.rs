//! The permission catalog of an application and its changes.

use std::collections::HashMap;
use std::path::PathBuf;
use std::time::Duration;

use async_trait::async_trait;
use serde_json::Value;
use trail_base::{EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_device::SimulatorAction;
use trail_ios_toolchain::{SimulatorCommand, SimulatorCommandResult};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{
    AppPermission, AppPermissionsProviderPayload, BiometricModality, BiometricsToolProvider, PermissionChangeImpact,
    PermissionContract, PermissionKind, PermissionStatus, PermissionsChangeObserving, PermissionsToolProvider,
    ToolSessionContext,
};

use super::change_watcher::IosSimulatorPermissionsChangeWatcher;
use super::notification_settings::simulator_data_directory;
use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "permissions");

const BASE_SETTABLE_STATUSES: [PermissionStatus; 3] =
    [PermissionStatus::NotDetermined, PermissionStatus::Denied, PermissionStatus::Granted];

struct InfoPlistSummary {
    keys: Vec<String>,
    display_name: Option<String>,
}

#[derive(Clone, Copy)]
enum PermissionWrite {
    Locationd { action: &'static str, service: &'static str },
    Tcc { service: &'static str, auth_version: u8, auth_value: Option<u8> },
}

/// How one permission is read and written.
enum PermissionControl {
    Location,
    Tcc { service: &'static str, auth_version: u8, limited: bool },
    ReadOnly { note: &'static str },
}

impl PermissionControl {
    fn of(kind: PermissionKind) -> Option<Self> {
        use PermissionKind as Kind;
        let tcc = |service| Self::Tcc { service, auth_version: 1, limited: false };
        Some(match kind {
            Kind::Location => Self::Location,
            Kind::Camera => tcc("kTCCServiceCamera"),
            Kind::Microphone => tcc("kTCCServiceMicrophone"),
            Kind::Photos => Self::Tcc { service: "kTCCServicePhotos", auth_version: 2, limited: true },
            Kind::Contacts => tcc("kTCCServiceAddressBook"),
            Kind::Calendar => tcc("kTCCServiceCalendar"),
            Kind::Reminders => tcc("kTCCServiceReminders"),
            Kind::Motion => tcc("kTCCServiceMotion"),
            Kind::MediaLibrary => tcc("kTCCServiceMediaLibrary"),
            Kind::Siri => tcc("kTCCServiceSiri"),
            Kind::Tracking => tcc("kTCCServiceUserTracking"),
            Kind::Bluetooth => tcc("kTCCServiceBluetoothAlways"),
            Kind::SpeechRecognition => tcc("kTCCServiceSpeechRecognition"),
            Kind::FaceId => tcc("kTCCServiceFaceID"),
            Kind::Health => Self::ReadOnly { note: "Health is not controllable through TCC." },
            Kind::LocalNetwork => Self::ReadOnly { note: "Local Network is not controllable in the iOS Simulator." },
            _ => return None,
        })
    }

    fn settable_statuses(&self) -> Vec<PermissionStatus> {
        use PermissionStatus as Status;
        match self {
            Self::Location => {
                vec![Status::NotDetermined, Status::Denied, Status::GrantedWhileUsing, Status::GrantedAlways]
            }
            Self::Tcc { limited: true, .. } => {
                vec![Status::NotDetermined, Status::Denied, Status::GrantedLimited, Status::Granted]
            }
            Self::Tcc { .. } => BASE_SETTABLE_STATUSES.to_vec(),
            Self::ReadOnly { .. } => Vec::new(),
        }
    }

    /// The write that puts the permission in `status`, `None` when it does not take that state.
    fn operation(&self, status: PermissionStatus) -> Option<PermissionWrite> {
        use PermissionStatus as Status;
        match *self {
            Self::Location => {
                let (action, service) = match status {
                    Status::GrantedWhileUsing => ("grant", "location"),
                    Status::GrantedAlways => ("grant", "location-always"),
                    Status::Denied => ("revoke", "location"),
                    Status::NotDetermined => ("reset", "location"),
                    _ => return None,
                };
                Some(PermissionWrite::Locationd { action, service })
            }
            Self::Tcc { service, auth_version, limited } => {
                let auth_value = match status {
                    Status::Granted => Some(2),
                    Status::Denied => Some(0),
                    Status::NotDetermined => None,
                    Status::GrantedLimited if limited => Some(3),
                    _ => return None,
                };
                Some(PermissionWrite::Tcc { service, auth_version, auth_value })
            }
            Self::ReadOnly { .. } => None,
        }
    }
}

#[async_trait]
impl PermissionsToolProvider for IosSimulatorToolsProvider {
    async fn list_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.require_context(context, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        self.read_permission_catalog(bundle_id, context).await
    }

    async fn set_permission(
        &self,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.require_context(context, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        // Writing TCC would report success while the service behind the permission is not
        // running, and the app under test would look broken instead of under-configured.
        self.feature_gate
            .require_features(&SimulatorAction::permission(kind.as_str()), context.device_id().native_identifier())
            .await?;
        if kind == PermissionKind::Notifications {
            if !BASE_SETTABLE_STATUSES.contains(&status) {
                return Err(unsupported_permission_state(kind, status));
            }
            let info = match self.read_info_plist(bundle_id, context).await {
                Ok(info) => Some(info),
                Err(error) => {
                    LOG.debug(
                        "Could not read app display name while setting notifications; using the bundle identifier",
                        &[("bundleId", LogValue::hash(bundle_id)), ("cause", LogValue::error(&error))],
                    );
                    None
                }
            };
            let display_name = info.and_then(|info| info.display_name).unwrap_or_else(|| bundle_id.to_owned());
            self.set_notification_status(status, bundle_id, &display_name, context).await?;
        } else {
            let operation = PermissionControl::of(kind)
                .and_then(|control| control.operation(status))
                .ok_or_else(|| unsupported_permission_state(kind, status))?;
            self.apply(operation, bundle_id, context).await?;
        }
        self.read_permission_catalog(bundle_id, context).await
    }

    async fn reset_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        PermissionContract::validate(bundle_id)?;
        self.require_context(context, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        let udid = context.device_id().native_identifier();
        self.run_required(
            self.xcrun(["simctl", "privacy", udid, "reset", "all", bundle_id]),
            "reset application permissions",
            context,
        )
        .await?;
        self.set_notification_status(PermissionStatus::NotDetermined, bundle_id, bundle_id, context).await?;
        self.read_permission_catalog(bundle_id, context).await
    }
}

#[async_trait]
impl PermissionsChangeObserving for IosSimulatorToolsProvider {
    /// One read spawns several processes (`simctl get_app_container`, `plutil`, `sqlite3`, the
    /// notification helper inside the Simulator); the file-system signal carries the changes.
    fn permissions_safety_interval(&self) -> Duration {
        Duration::from_secs(30)
    }

    /// Signals on writes to the host files every permission read comes from: `TCC.db` (and its
    /// WAL), locationd's `clients.plist` and SpringBoard's `VersionedSectionInfo.plist`, all under
    /// the device's data directory. The paths follow from the UDID, so no process is spawned, not
    /// even once. A signal is any change there, not only this application's: the reader drops an
    /// unchanged list.
    async fn permission_changes(&self, bundle_id: &str, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        PermissionContract::validate(bundle_id)?;
        self.require_context(context, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        let udid = context.device_id().native_identifier();
        let data = simulator_data_directory(udid);
        Ok(IosSimulatorPermissionsChangeWatcher::open(
            IosSimulatorPermissionsChangeWatcher::permission_targets(&data),
            &data,
            udid,
        ))
    }
}

impl IosSimulatorToolsProvider {
    async fn read_permission_catalog(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        let info = self.read_info_plist(bundle_id, context).await?;
        let mut declared: HashMap<PermissionKind, Vec<String>> = HashMap::new();
        for key in info.keys.iter().filter(|key| key.ends_with("UsageDescription")) {
            declared.entry(permission_kind_for_usage_key(key)).or_default().push(key.clone());
        }
        // Only Face ID asks: a Touch ID device has no such permission. Unknown counts as Face ID.
        if declared.contains_key(&PermissionKind::FaceId)
            && self.biometric_sensor(context).await.unwrap_or(BiometricModality::Face) != BiometricModality::Face
        {
            declared.remove(&PermissionKind::FaceId);
        }

        let location = async {
            if declared.contains_key(&PermissionKind::Location) {
                self.read_location_authorization(bundle_id, context).await
            } else {
                None
            }
        };
        let (location, rows, notifications) = tokio::join!(
            location,
            self.read_tcc_rows(bundle_id, context),
            self.notification_settings.notification_status(bundle_id, context.device_id().native_identifier()),
        );
        let notifications = notifications?;
        let declares_nothing = declared.is_empty();

        // Allow and deny are live; SpringBoard never takes a decision back on its own.
        let mut impacts = impact_map(&BASE_SETTABLE_STATUSES, false);
        impacts.insert(PermissionStatus::NotDetermined, PermissionChangeImpact::SpringboardRestart);
        let mut permissions = vec![AppPermission::new(
            PermissionKind::Notifications,
            notifications,
            BASE_SETTABLE_STATUSES.to_vec(),
            vec!["UNUserNotificationCenter".to_owned()],
            impacts,
            None,
        )];
        for (kind, usage_keys) in declared {
            let Some(control) = PermissionControl::of(kind) else {
                permissions.push(AppPermission::new(
                    kind,
                    PermissionStatus::Unknown,
                    Vec::new(),
                    usage_keys,
                    HashMap::new(),
                    Some("The permission is declared but cannot be controlled in the iOS Simulator.".to_owned()),
                ));
                continue;
            };
            let status = match &control {
                PermissionControl::Location => location_status(location),
                PermissionControl::ReadOnly { .. } => PermissionStatus::Unknown,
                PermissionControl::Tcc { service, .. } => {
                    rows.get(*service).map_or(PermissionStatus::NotDetermined, |auth| tcc_status(*auth))
                }
            };
            let settable = control.settable_statuses();
            let impacts = impact_map(&settable, matches!(control, PermissionControl::Tcc { .. }));
            let note = match control {
                PermissionControl::ReadOnly { note } => Some(note.to_owned()),
                _ => None,
            };
            permissions.push(AppPermission::new(kind, status, settable, usage_keys, impacts, note));
        }
        let note = declares_nothing.then(|| "The app declares no usage keys in Info.plist.".to_owned());
        Ok(AppPermissionsProviderPayload::new(bundle_id, permissions, note))
    }

    async fn read_info_plist(&self, bundle_id: &str, context: &ToolSessionContext) -> TrailResult<InfoPlistSummary> {
        let udid = context.device_id().native_identifier();
        let container = self
            .run_required(
                self.xcrun(["simctl", "get_app_container", udid, bundle_id, "app"]),
                "locate application bundle",
                context,
            )
            .await?
            .standard_output
            .trim()
            .to_owned();
        if container.is_empty() {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The application bundle could not be located in the iOS Simulator.",
            )
            .detail("bundleId", bundle_id));
        }
        let path = format!("{container}/Info.plist");
        let result = self
            .run_required(
                SimulatorCommand::new("/usr/bin/plutil", ["-convert", "json", "-o", "-", &path])
                    .output_limit_bytes(4 * 1_024 * 1_024),
                "read application Info.plist",
                context,
            )
            .await?;
        let object: serde_json::Map<String, Value> =
            serde_json::from_str(&result.standard_output).map_err(|error| {
                LOG.debug(
                    "The application Info.plist is not a JSON object",
                    &[("bundleId", LogValue::hash(bundle_id)), ("cause", LogValue::error(&error))],
                );
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The application Info.plist could not be decoded.",
                )
                .detail("bundleId", bundle_id)
            })?;
        let display_name = ["CFBundleDisplayName", "CFBundleName"]
            .iter()
            .find_map(|key| object.get(*key).and_then(Value::as_str))
            .map(str::to_owned);
        Ok(InfoPlistSummary { keys: object.keys().cloned().collect(), display_name })
    }

    async fn read_tcc_rows(&self, bundle_id: &str, context: &ToolSessionContext) -> HashMap<String, i64> {
        let sql = format!("SELECT service, auth_value FROM access WHERE client='{bundle_id}';");
        let database = tcc_database_path(context).to_string_lossy().into_owned();
        let command = SimulatorCommand::new("/usr/bin/sqlite3", [database, sql]).output_limit_bytes(4 * 1_024 * 1_024);
        let Some(result) = self.run_optional(command, "read TCC permissions", context).await else {
            return HashMap::new();
        };
        result
            .standard_output
            .split('\n')
            .filter_map(|line| {
                let (service, value) = line.split_once('|')?;
                Some((service.to_owned(), value.parse().ok()?))
            })
            .collect()
    }

    async fn read_location_authorization(&self, bundle_id: &str, context: &ToolSessionContext) -> Option<i64> {
        let escaped = bundle_id.replace('.', "\\.");
        let clients = location_clients_path(context).to_string_lossy().into_owned();
        for key_path in [format!("i{escaped}:"), escaped] {
            let key_path = format!("{key_path}.Authorization");
            let command = SimulatorCommand::new("/usr/bin/plutil", ["-extract", &key_path, "raw", "-o", "-", &clients])
                .output_limit_bytes(64 * 1_024);
            let Some(result) = self.run_optional(command, "read location authorization", context).await else {
                continue;
            };
            match result.standard_output.trim().parse() {
                Ok(value) => return Some(value),
                Err(error) => LOG.debug(
                    "Could not decode location authorization",
                    &[
                        ("bundleId", LogValue::hash(bundle_id)),
                        ("value", LogValue::private(&result.standard_output)),
                        ("cause", LogValue::error(&error)),
                    ],
                ),
            }
        }
        None
    }

    async fn apply(
        &self,
        operation: PermissionWrite,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        match operation {
            PermissionWrite::Locationd { action, service } => {
                let udid = context.device_id().native_identifier();
                self.run_required(
                    self.xcrun(["simctl", "privacy", udid, action, service, bundle_id]),
                    "change location permission",
                    context,
                )
                .await?;
            }
            PermissionWrite::Tcc { service, auth_version, auth_value } => {
                let sql = match auth_value {
                    Some(value) => format!(
                        "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, \
                         auth_version, indirect_object_identifier, flags) VALUES \
                         ('{service}','{bundle_id}',0,{value},2,{auth_version},'UNUSED',0);"
                    ),
                    None => format!(
                        "DELETE FROM access WHERE service='{service}' AND client='{bundle_id}' AND client_type=0;"
                    ),
                };
                let database = tcc_database_path(context).to_string_lossy().into_owned();
                self.run_required(
                    SimulatorCommand::new("/usr/bin/sqlite3", [database, sql]).output_limit_bytes(64 * 1_024),
                    "change TCC permission",
                    context,
                )
                .await?;
            }
        }
        Ok(())
    }

    async fn set_notification_status(
        &self,
        status: PermissionStatus,
        bundle_id: &str,
        display_name: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        self.notification_settings
            .set_notification_status(status, bundle_id, display_name, context.device_id().native_identifier())
            .await
            .map(drop)
    }

    async fn run_required(
        &self,
        command: SimulatorCommand,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<SimulatorCommandResult> {
        let result = match self.command_executor.run(command, self.mutation_timeout()).await {
            Ok(result) => result,
            Err(error) => {
                let timed_out = error.code == TrailErrorCode::Timeout;
                LOG.debug(
                    "A permission command did not run to its end",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::public(context.device_id().clone())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                if timed_out {
                    return Err(TrailError::new(
                        TrailErrorCode::Timeout,
                        "The iOS Simulator permission operation exceeded its deadline.",
                    )
                    .retryable(true)
                    .detail("deviceId", context.device_id().as_str()));
                }
                return Err(permission_transport_error(context));
            }
        };
        if !result.termination.succeeded() {
            LOG.debug(
                "A permission command returned a native failure",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::public(context.device_id().clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(permission_transport_error(context));
        }
        if !result.standard_error.is_empty() {
            LOG.debug(
                "A permission command completed with a diagnostic",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::public(context.device_id().clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
        }
        Ok(result)
    }

    async fn run_optional(
        &self,
        command: SimulatorCommand,
        operation: &str,
        context: &ToolSessionContext,
    ) -> Option<SimulatorCommandResult> {
        match self.command_executor.run(command, self.mutation_timeout()).await {
            Ok(result) if result.termination.succeeded() => Some(result),
            Ok(result) => {
                LOG.debug(
                    "An optional permission read was unavailable",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::public(context.device_id().clone())),
                        ("stderr", LogValue::private(&result.standard_error)),
                    ],
                );
                None
            }
            Err(error) => {
                LOG.debug(
                    "An optional permission read failed",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::public(context.device_id().clone())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                None
            }
        }
    }
}

fn permission_kind_for_usage_key(key: &str) -> PermissionKind {
    use PermissionKind as Kind;
    match key {
        _ if key.starts_with("NSLocation") => Kind::Location,
        "NSCameraUsageDescription" => Kind::Camera,
        "NSMicrophoneUsageDescription" => Kind::Microphone,
        "NSPhotoLibraryUsageDescription" | "NSPhotoLibraryAddUsageDescription" => Kind::Photos,
        "NSContactsUsageDescription" => Kind::Contacts,
        _ if key.starts_with("NSCalendars") => Kind::Calendar,
        _ if key.starts_with("NSReminders") => Kind::Reminders,
        "NSMotionUsageDescription" => Kind::Motion,
        "NSAppleMusicUsageDescription" => Kind::MediaLibrary,
        "NSSiriUsageDescription" => Kind::Siri,
        "NSUserTrackingUsageDescription" => Kind::Tracking,
        _ if key.starts_with("NSBluetooth") => Kind::Bluetooth,
        "NSSpeechRecognitionUsageDescription" => Kind::SpeechRecognition,
        "NSFaceIDUsageDescription" => Kind::FaceId,
        _ if key.starts_with("NSHealth") => Kind::Health,
        "NSLocalNetworkUsageDescription" => Kind::LocalNetwork,
        _ => Kind::Unknown,
    }
}

/// A TCC change is written straight to `TCC.db`, which a running app never re-reads: its process
/// keeps the status it had (measured on iOS 27.2, Contacts, even after a background/foreground
/// cycle). The app sees it only from a new process, as on a real device, where revoking a
/// permission in Settings ends the app.
fn impact_map(settable: &[PermissionStatus], restarts_app: bool) -> HashMap<PermissionStatus, PermissionChangeImpact> {
    let impact = if restarts_app { PermissionChangeImpact::AppRestart } else { PermissionChangeImpact::None };
    settable.iter().map(|status| (*status, impact)).collect()
}

fn tcc_status(auth_value: i64) -> PermissionStatus {
    match auth_value {
        0 => PermissionStatus::Denied,
        2 => PermissionStatus::Granted,
        3 => PermissionStatus::GrantedLimited,
        _ => PermissionStatus::Unknown,
    }
}

fn location_status(authorization: Option<i64>) -> PermissionStatus {
    match authorization {
        None => PermissionStatus::NotDetermined,
        Some(1) => PermissionStatus::Denied,
        Some(2) => PermissionStatus::GrantedWhileUsing,
        Some(4) => PermissionStatus::GrantedAlways,
        Some(_) => PermissionStatus::Unknown,
    }
}

fn permission_transport_error(context: &ToolSessionContext) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not inspect or change iOS Simulator permissions.")
        .retryable(true)
        .detail("deviceId", context.device_id().as_str())
}

fn unsupported_permission_state(kind: PermissionKind, status: PermissionStatus) -> TrailError {
    TrailError::new(
        TrailErrorCode::InvalidArgument,
        "The permission does not accept the requested state in the iOS Simulator.",
    )
    .detail("kind", kind.as_str())
    .detail("status", status.as_str())
}

fn tcc_database_path(context: &ToolSessionContext) -> PathBuf {
    simulator_data_directory(context.device_id().native_identifier()).join("Library/TCC/TCC.db")
}

fn location_clients_path(context: &ToolSessionContext) -> PathBuf {
    simulator_data_directory(context.device_id().native_identifier()).join("Library/Caches/locationd/clients.plist")
}
