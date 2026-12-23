//! App Data as a Session sees it: opaque source tokens, the boot fence and the catalog.

use std::sync::Arc;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_android::tooling::HostToolResolution;
use trail_base::TrailErrorCode;
#[cfg(unix)]
use trail_diagnostics::AppDataReadTableRequest;
use trail_diagnostics::{AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataToolProvider};
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus};

use super::support::{BOOT, FakeAdb, FakeLocator, OTHER_BOOT, Session, configuration, host_tools, on_device, provider};
use crate::{AndroidEmulatorPlatform, AndroidEmulatorToolsProvider};

const APPLICATION_ID: &str = "com.example.app";

const PREFERENCES_ONLY: &str = "prefs.xml\n===TRAIL===\n===TRAIL===\n";

/// The fake adb, with an app whose container holds what `listing` says, and no database sidecar.
struct DiscoveringAdb {
    adb: Arc<FakeAdb>,
    listing: &'static str,
}

impl CommandRunner for DiscoveringAdb {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        let script = command.arguments.last().map_or("", String::as_str);
        let answer = if script.contains("trail_list shared_prefs") {
            Some(self.listing)
        } else if script.contains("trail-app-data-exists") {
            Some("missing\n")
        } else {
            None
        };
        match answer {
            Some(text) => Ok(CommandResult {
                termination: CommandTermination::Exited(0),
                standard_output: text.to_owned(),
                standard_error: String::new(),
            }),
            None => self.adb.run(command, timeout).await,
        }
    }
}

fn discovering_with(
    adb: Arc<FakeAdb>,
    listing: &'static str,
    tools: HostToolResolution,
) -> AndroidEmulatorToolsProvider {
    AndroidEmulatorPlatform::with_resolution(
        configuration(),
        Ok(tools),
        Arc::new(DiscoveringAdb { adb, listing }),
        Arc::new(FakeLocator(None)),
    )
}

fn discovering(adb: Arc<FakeAdb>) -> AndroidEmulatorToolsProvider {
    discovering_with(adb, PREFERENCES_ONLY, host_tools())
}

fn boot_reads(adb: &FakeAdb) -> usize {
    adb.count(&on_device(&["shell", "cat", "/proc/sys/kernel/random/boot_id"]))
}

#[tokio::test]
async fn only_source_ids_issued_by_the_list_are_accepted() {
    let session = Session::open().await;
    let provider = discovering(FakeAdb::new());
    let context = session.context();
    let request = AppDataListSourcesRequest::new(APPLICATION_ID).unwrap();

    let first = provider.list_app_data_sources(&request, &context).await.unwrap();
    let second = provider.list_app_data_sources(&request, &context).await.unwrap();
    let listed = &first.sources[0];

    assert!(listed.source_id.starts_with("android-app-data-"));
    assert_ne!(listed.source_id, "shared_prefs");
    assert_eq!(second.sources[0].source_id, listed.source_id);

    let read = AppDataReadContentRequest::new(APPLICATION_ID, listed.source_id.clone()).unwrap();
    let content = provider.read_app_data_content(&read, &context).await.unwrap();
    let AppDataContent::KeyValue { groups, .. } = content else {
        panic!("the preferences token must resolve to key-value content");
    };
    assert!(groups.is_empty());

    let unissued = AppDataReadContentRequest::new(APPLICATION_ID, "shared_prefs").unwrap();
    let error = provider.read_app_data_content(&unissued, &context).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("reason"), Some("provider_token"));
}

#[tokio::test]
async fn a_source_list_crossing_a_reboot_is_not_published() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let session = Session::open().await;
    let request = AppDataListSourcesRequest::new(APPLICATION_ID).unwrap();

    let error = discovering(adb.clone()).list_app_data_sources(&request, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    // The instance the list was read from, then the fence after it.
    assert_eq!(boot_reads(&adb), 2);
}

#[tokio::test]
async fn content_read_across_a_reboot_is_not_returned() {
    let adb = FakeAdb::new();
    let session = Session::open().await;
    let provider = discovering(adb.clone());
    let context = session.context();
    let list = AppDataListSourcesRequest::new(APPLICATION_ID).unwrap();
    let source_id = provider.list_app_data_sources(&list, &context).await.unwrap().sources.remove(0).source_id;
    adb.boot_identities(&[BOOT, OTHER_BOOT]);

    let read = AppDataReadContentRequest::new(APPLICATION_ID, source_id).unwrap();
    let error = provider.read_app_data_content(&read, &context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
}

/// The database is copied by a real process, so the adb of this test is a script that prints it.
#[cfg(unix)]
#[tokio::test]
async fn a_table_read_across_a_reboot_is_not_returned() {
    use std::os::unix::fs::PermissionsExt;

    let fixture = tempfile::tempdir().unwrap();
    let database = fixture.path().join("app.db");
    rusqlite::Connection::open(&database)
        .unwrap()
        .execute_batch("CREATE TABLE items(id INTEGER); INSERT INTO items VALUES(1);")
        .unwrap();
    let script = fixture.path().join("adb");
    std::fs::write(&script, format!("#!/bin/sh\nexec cat '{}'\n", database.display())).unwrap();
    std::fs::set_permissions(&script, std::fs::Permissions::from_mode(0o755)).unwrap();
    let mut tools = host_tools();
    tools.adb.executable_path = script;
    let adb = FakeAdb::new();
    let session = Session::open().await;
    let provider = discovering_with(adb.clone(), "===TRAIL===\napp.db\n===TRAIL===\n", tools);
    let context = session.context();
    let list = AppDataListSourcesRequest::new(APPLICATION_ID).unwrap();
    let source_id = provider.list_app_data_sources(&list, &context).await.unwrap().sources.remove(0).source_id;
    // The instance, the two fences of a stable snapshot, then the fence after the read.
    adb.boot_identities(&[BOOT, BOOT, BOOT, OTHER_BOOT]);
    let before = boot_reads(&adb);

    let read = AppDataReadTableRequest::new(APPLICATION_ID, source_id, "items", 0, 100, false).unwrap();
    let error = provider.read_app_data_table(&read, &context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    assert_eq!(boot_reads(&adb) - before, 4);
}

#[test]
fn the_catalog_advertises_the_three_operations_as_conditional_on_run_as() {
    let capability = provider(FakeAdb::new()).app_data_capability();

    assert_eq!(capability.id, ToolCapabilityId::AppData);
    assert_eq!(capability.status, ToolCapabilityStatus::Degraded);
    let operations: Vec<&str> = capability.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(operations, ["listSources", "readContent", "readTable"]);
    assert!(capability.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Degraded));
    assert_eq!(
        capability.diagnostic.map(|diagnostic| diagnostic.code),
        Some("android_app_data_run_as_conditional".to_owned())
    );
}
