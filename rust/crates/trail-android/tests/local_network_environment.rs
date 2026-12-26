//! adb's mDNS follows the user's Wi-Fi gesture.
//!
//! The intent is process-wide, so it is bound only in this test binary, one test at a time. Unix
//! only: it reads the environment a child got through `/usr/bin/env`.
#![cfg(unix)]

use std::collections::BTreeMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use tokio::sync::Mutex;
use trail_android::command::{AndroidCommand, CommandRunner, SubprocessRunner, bind_mdns_intent, mdns_overrides};

static INTENT: Mutex<()> = Mutex::const_new(());

async fn environment(extra: &[(&str, &str)]) -> String {
    let mut command = AndroidCommand::new("/usr/bin/env", Vec::<String>::new());
    command.environment = extra.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect();
    SubprocessRunner.run(command, Duration::from_secs(10)).await.unwrap().standard_output
}

#[tokio::test]
async fn before_the_gesture_every_child_gets_adb_mdns_off_and_after_it_the_environment_is_left_alone() {
    let _serialized = INTENT.lock().await;
    let granted = Arc::new(AtomicBool::new(false));
    let intent = Arc::clone(&granted);
    bind_mdns_intent(move || intent.load(Ordering::SeqCst));

    let off: BTreeMap<String, String> =
        [("ADB_MDNS".to_owned(), "0".to_owned()), ("ADB_MDNS_OPENSCREEN".to_owned(), "0".to_owned())].into();
    assert_eq!(mdns_overrides(), off);
    let before = environment(&[]).await;
    assert!(before.contains("ADB_MDNS=0"));
    assert!(before.contains("ADB_MDNS_OPENSCREEN=0"));

    granted.store(true, Ordering::SeqCst);
    assert!(mdns_overrides().is_empty());
    assert!(!environment(&[]).await.contains("ADB_MDNS=0"));
}

#[tokio::test]
async fn with_the_intent_not_granted_a_commands_own_environment_wins() {
    let _serialized = INTENT.lock().await;
    bind_mdns_intent(|| false);

    let output = environment(&[("ADB_MDNS", "1")]).await;

    assert!(output.contains("ADB_MDNS=1"));
    assert!(!output.contains("ADB_MDNS=0"));
}
