//! What Trail does to an application, told to who follows what the phone shows.

use std::sync::{Arc, Mutex};

use futures_util::FutureExt as _;
use trail_application::{ApplicationConnection as _, ApplicationLaunchOptions};
use trail_base::capability_of;
use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_device_contracts::{IosDeviceByteTransportFailure, IosDeviceLaunchedProcess, IosDeviceLogsConnection};
use trail_runtime::{
    DeviceSessionConnection as _, PerceptionOutputConnection as _, PerceptionRequest, SessionConnectionContext,
    SessionContextBindingConnection as _,
};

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

#[tokio::test]
async fn an_application_starts_with_an_accessibility_connection_of_its_own() {
    let phone = FakePhone::new(Vec::new());
    // Whether each connection so far was closed.
    let connections_at_start = Arc::new(Mutex::new(Vec::new()));
    phone.services.script.lock().unwrap().launch = Some(Arc::new({
        let (ax, connections) = (phone.ax.clone(), connections_at_start.clone());
        move || {
            connections.lock().unwrap().push(ax.transports().iter().map(|one| one.is_closed()).collect::<Vec<_>>());
            IosDeviceLaunchedProcess::new(1)
        }
    }));

    phone.connection.launch_application(APP, ApplicationLaunchOptions::default()).await.unwrap();
    phone.connection.activate_application(APP).await.unwrap();
    assert_eq!(*connections_at_start.lock().unwrap(), [vec![false], vec![true, false]]);

    phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_read_from_before_relaunch_cannot_close_the_new_accessibility_connection() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    let phone = FakePhone::new(vec![2]);
    phone.ax.add(2, FakeRemoteAxElement { frame: Some((0.0, 790.0, 100.0, 84.0)), ..Default::default() });
    phone.services.script.lock().unwrap().launch = Some(Arc::new({
        let ax = phone.ax.clone();
        move || {
            ax.update(2, |tab| tab.identifier = "tab.journeys".to_owned());
            IosDeviceLaunchedProcess::new(u32::try_from(ax.pid).unwrap())
        }
    }));
    let request = PerceptionRequest::new(APP).unwrap();
    phone.connection.capture_perception(&request).await.unwrap();

    // Leave one request on the old connection until the new app has started.
    let reading = phone.connection.capture_perception(&request);
    tokio::pin!(reading);
    assert!(futures_util::poll!(&mut reading).is_pending());
    let options = ApplicationLaunchOptions { relaunch: true, ..Default::default() };
    phone.connection.launch_application(APP, options).await.unwrap();
    let screen = reading.await.unwrap();
    let identifiers: Vec<_> = screen.nodes.iter().filter_map(|node| node.accessibility_identifier.as_deref()).collect();
    assert_eq!(identifiers, ["tab.journeys"]);
    assert_eq!(phone.ax.transports().iter().map(|one| one.is_closed()).collect::<Vec<_>>(), [true, false]);
    phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_read_during_relaunch_uses_the_connection_being_opened_for_the_app() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/138
    let phone = FakePhone::new(vec![2]);
    phone.ax.add(2, FakeRemoteAxElement { frame: Some((0.0, 790.0, 100.0, 84.0)), ..Default::default() });
    phone.services.script.lock().unwrap().launch = Some(Arc::new(|| IosDeviceLaunchedProcess::new(4242)));
    let options = ApplicationLaunchOptions { relaunch: true, ..Default::default() };
    let request = PerceptionRequest::new(APP).unwrap();
    // Start reading while the handshake for the app is still in flight.
    let launch = phone.connection.launch_application(APP, options);
    tokio::pin!(launch);
    assert!(futures_util::poll!(&mut launch).is_pending());
    assert_eq!(phone.ax.transports().len(), 1);
    let reading = phone.connection.capture_perception(&request);
    tokio::pin!(reading);
    assert!(futures_util::poll!(&mut reading).is_pending());
    let (launch, reading) = tokio::join!(launch, reading);
    launch.unwrap();
    reading.unwrap();
    assert_eq!(phone.ax.transports().len(), 1);
    phone.connection.shutdown().await;
}

#[tokio::test]
async fn an_application_starts_without_the_accessibility_service_too() {
    let phone = FakePhone::new(Vec::new());
    phone.ax.set_open_failure(Some(IosDeviceByteTransportFailure::ServiceUnavailable("Not there.".into())));
    phone.services.script.lock().unwrap().launch = Some(Arc::new(|| IosDeviceLaunchedProcess::new(1)));

    phone.connection.launch_application(APP, ApplicationLaunchOptions::default()).await.unwrap();

    phone.connection.shutdown().await;
}

#[tokio::test]
async fn physical_devices_explain_how_to_test_a_push() {
    use trail_application::{NotificationOperation, PushMessage};
    use trail_base::TrailErrorCode;

    let phone = FakePhone::new(Vec::new());
    let push = NotificationOperation::SendPush(
        PushMessage::new(APP.into(), Some("Order ready".into()), None, None, None).unwrap(),
    );
    let error = phone.connection.perform_notification(&push).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("capability"), Some("sendPush"));
    assert_eq!(error.detail_value("reason"), Some("push_requires_simulator"));
    assert!(error.message.contains("APNs"));
    assert!(error.message.contains("iOS Simulator"));

    let error = phone.connection.perform_notification(&NotificationOperation::OpenNotifications).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("capability"), Some("openNotifications"));
    phone.connection.shutdown().await;
}
