//! What the crash watch borrows from the Session with an iPhone. It asks for it by type: while the
//! connection does not offer it, no crash of the phone is seen.

use std::sync::Arc;
use std::time::SystemTime;

use futures_util::FutureExt as _;
use trail_application::{ApplicationConnection as _, ApplicationLaunchOptions};
use trail_base::capability_of;
use trail_ios_device_contracts::IosDeviceCrashConnection;
use trail_ios_shared::IosSignalBroadcast;
use trail_runtime::{DeviceSessionConnection as _, SessionConnectionContext, SessionContextBindingConnection as _};

use super::fake_phone::{APP, FakePhone};

#[tokio::test]
async fn the_crash_watch_hears_what_opens_what_trail_ends_and_what_is_under_test() {
    let phone = FakePhone::new(Vec::new());
    let watch = capability_of::<dyn IosDeviceCrashConnection, _>(&phone.connection).unwrap();

    let selections = Arc::new(IosSignalBroadcast::new());
    let changes = selections.clone();
    let mut context = SessionConnectionContext::new(
        Arc::new(|| async { Some(APP.to_owned()) }.boxed()),
        Arc::new(|_| async { Ok(()) }.boxed()),
    );
    context.selection_changes = Arc::new(move || changes.subscribe());
    phone.connection.bind_session(context);
    let mut selected = watch.selected_application_changes();
    selections.signal();
    assert_eq!(selected.next().await, Some(()));
    assert_eq!(watch.selected_application_id().await.as_deref(), Some(APP));

    // The phone refuses the launch; it may have ended and opened the app all the same.
    let mut starts = watch.process_starts().subscribe();
    let relaunch = ApplicationLaunchOptions { relaunch: true, ..ApplicationLaunchOptions::default() };
    phone.connection.launch_application(APP, relaunch).await.unwrap_err();
    assert_eq!(starts.next().await.unwrap().application_id.as_deref(), Some(APP));
    assert!(watch.expected_exits().covers(APP, None, SystemTime::now()));

    let services = watch.device_services().unwrap();
    let mut processes = watch.application_process_changes();
    services.foreground_processes().await.unwrap();
    phone.services.script.lock().unwrap().foreground.clear();
    services.foreground_processes().await.unwrap();
    assert_eq!(processes.next().await, Some(()));

    phone.connection.shutdown().await;
}
