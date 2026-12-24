//! What Trail does to an application, told to who follows what the phone shows.

use std::sync::Arc;

use futures_util::FutureExt as _;
use trail_application::ApplicationConnection as _;
use trail_base::capability_of;
use trail_ios_device_contracts::IosDeviceLogsConnection;
use trail_runtime::{DeviceSessionConnection as _, SessionConnectionContext, SessionContextBindingConnection as _};

use super::fake_phone::{APP, FakePhone};

#[tokio::test]
async fn ending_or_removing_an_application_says_the_screen_may_have_changed() {
    let phone = FakePhone::new(Vec::new());
    phone.connection.bind_session(SessionConnectionContext::new(
        Arc::new(|| async { Some(APP.to_owned()) }.boxed()),
        Arc::new(|_| async { Ok(()) }.boxed()),
    ));
    let session = capability_of::<dyn IosDeviceLogsConnection, _>(&phone.connection).unwrap();
    let mut activity = session.activity().subscribe();

    phone.connection.terminate_application(APP).await.unwrap();
    assert_eq!(activity.next().now_or_never(), Some(Some(())));

    // The phone refuses both; it may have ended the application all the same.
    phone.connection.uninstall_application(APP).await.unwrap_err();
    assert_eq!(activity.next().now_or_never(), Some(Some(())));
    phone.connection.reset_application(APP).await.unwrap_err();
    assert_eq!(activity.next().now_or_never(), Some(Some(())));

    phone.connection.shutdown().await;
}
