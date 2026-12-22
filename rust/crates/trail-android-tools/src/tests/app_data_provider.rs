//! App Data as a Session sees it: opaque source tokens, the boot fence and the catalog.

use std::sync::Arc;
use std::time::Duration;

use trail_android::command::{AndroidCommand, CommandError, CommandResult, CommandRunner, CommandTermination};
use trail_base::TrailErrorCode;
use trail_diagnostics::{
    AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataToolProvider,
};
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus};

use super::support::{BOOT, FakeAdb, FakeLocator, OTHER_BOOT, Session, configuration, host_tools, provider};
use crate::{AndroidEmulatorPlatform, AndroidEmulatorToolsProvider};

const APPLICATION_ID: &str = "com.example.app";

/// The fake adb, with an app whose container holds one preferences file.
struct DiscoveringAdb(Arc<FakeAdb>);

impl CommandRunner for DiscoveringAdb {
    async fn run(&self, command: AndroidCommand, timeout: Duration) -> Result<CommandResult, CommandError> {
        if command.arguments.last().is_some_and(|script| script.contains("trail_list shared_prefs")) {
            return Ok(CommandResult {
                termination: CommandTermination::Exited(0),
                standard_output: "prefs.xml\n===TRAIL===\n===TRAIL===\n".to_owned(),
                standard_error: String::new(),
            });
        }
        self.0.run(command, timeout).await
    }
}

fn discovering(adb: Arc<FakeAdb>) -> AndroidEmulatorToolsProvider {
    AndroidEmulatorPlatform::with_resolution(
        configuration(),
        Ok(host_tools()),
        Arc::new(DiscoveringAdb(adb)),
        Arc::new(FakeLocator(None)),
    )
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

    let error = discovering(adb).list_app_data_sources(&request, &session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert!(error.retryable);
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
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
