use std::path::Path;

use trail_base::TrailErrorCode;
use trail_diagnostics::{AppDataContent, AppDataListSourcesRequest, AppDataSourceKind, AppDataToolProvider};

use super::support::{ScriptedExecutor, Session, output, provider};

use crate::IosSimulatorAppDataReader;

const APP: &str = "com.example.fixture";

#[tokio::test]
async fn an_app_without_a_data_container_has_no_data_to_show() {
    let session = Session::open().await;
    let request = AppDataListSourcesRequest::new(APP).unwrap();
    for response in ["(null)\n", "\n"] {
        let diagnostics = provider(ScriptedExecutor::new([output(response)]));
        let error = diagnostics.list_app_data_sources(&request, &session.context()).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::TargetNotFound);
        assert_eq!(error.detail_value("reason"), Some("app_data_container_missing"));
        assert_eq!(error.detail_value("applicationId"), Some(APP));
        assert_eq!(error.message, "This app has no data to show.");
        assert!(!error.retryable);
    }
}

#[tokio::test]
async fn a_malformed_container_path_is_still_a_transport_error() {
    let session = Session::open().await;
    let request = AppDataListSourcesRequest::new(APP).unwrap();
    for response in ["relative", "/first\n/second"] {
        let diagnostics = provider(ScriptedExecutor::new([output(response)]));
        let error = diagnostics.list_app_data_sources(&request, &session.context()).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
        assert!(error.retryable);
    }
}

#[test]
fn discovers_and_reads_user_defaults_and_async_storage() {
    let root = tempfile::tempdir().unwrap();
    let preferences = root.path().join("Library/Preferences");
    let storage = root.path().join("Documents/RCTAsyncLocalStorage_V1");
    std::fs::create_dir_all(&preferences).unwrap();
    std::fs::create_dir_all(&storage).unwrap();
    let mut profile = plist::Dictionary::new();
    profile.insert("name".to_owned(), "Trail".into());
    let mut values = plist::Dictionary::new();
    values.insert("enabled".to_owned(), true.into());
    values.insert("profile".to_owned(), plist::Value::Dictionary(profile));
    plist::Value::Dictionary(values).to_file_binary(preferences.join(format!("{APP}.plist"))).unwrap();
    std::fs::write(storage.join("manifest.json"), r#"{"inline":"value"}"#).unwrap();

    let reader = IosSimulatorAppDataReader::new(root.path(), APP);
    let sources = reader.list_sources().unwrap();
    assert_eq!(
        sources.sources.iter().map(|source| source.kind).collect::<Vec<_>>(),
        [AppDataSourceKind::AsyncStorage, AppDataSourceKind::UserDefaults]
    );

    let content = reader.read_content(&format!("Library/Preferences/{APP}.plist")).unwrap();
    let AppDataContent::KeyValue { groups, truncated, .. } = content else {
        panic!("expected key-value App Data");
    };
    assert!(!truncated);
    assert!(groups[0].entries.iter().any(|entry| entry.key == "profile.name" && entry.value == "Trail"));
}

#[test]
fn user_defaults_preserves_numbers_and_booleans() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/102
    let root = tempfile::tempdir().unwrap();
    let source = format!("Library/Preferences/{APP}.plist");
    let path = root.path().join(&source);
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let mut values = plist::Dictionary::new();
    values.insert("integer0".into(), 0.into());
    values.insert("integer1".into(), 1.into());
    values.insert("real0".into(), 0.0.into());
    values.insert("real1".into(), 1.0.into());
    values.insert("off".into(), false.into());
    values.insert("on".into(), true.into());
    values.insert("array".into(), plist::Value::Array(vec![0.into(), 1.0.into(), false.into(), true.into()]));
    plist::Value::Dictionary(values).to_file_binary(path).unwrap();

    let reader = IosSimulatorAppDataReader::new(root.path(), APP);
    let AppDataContent::KeyValue { groups, .. } = reader.read_content(&source).unwrap() else {
        panic!("expected key-value App Data");
    };
    let entries = groups[0]
        .entries
        .iter()
        .map(|entry| (entry.key.as_str(), entry.value.as_str(), entry.value_type.as_deref()))
        .collect::<Vec<_>>();
    assert_eq!(
        entries,
        [
            ("array", "[0,1,false,true]", Some("array")),
            ("integer0", "0", Some("number")),
            ("integer1", "1", Some("number")),
            ("off", "false", Some("boolean")),
            ("on", "true", Some("boolean")),
            ("real0", "0", Some("number")),
            ("real1", "1", Some("number")),
        ]
    );
}

fn database(path: &Path) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    let connection = rusqlite::Connection::open(path).unwrap();
    connection
        .execute_batch(
            "CREATE TABLE items(id INTEGER, value TEXT); INSERT INTO items VALUES(1,'one'),(2,'two'),(3,'three');",
        )
        .unwrap();
}

#[test]
fn reads_exact_bounded_pages() {
    let root = tempfile::tempdir().unwrap();
    database(&root.path().join("Documents/items.sqlite"));

    let reader = IosSimulatorAppDataReader::new(root.path(), APP);
    let page = reader.read_table("Documents/items.sqlite", "items", 1, 1, false).unwrap();
    assert_eq!(page.columns, ["id", "value"]);
    assert_eq!(page.rows, [["2", "two"]]);
    assert_eq!(page.total_rows, 3);
    assert_eq!(page.offset, 1);
}
