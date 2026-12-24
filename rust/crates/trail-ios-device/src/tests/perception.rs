//! What a physical iPhone's screen reads as, over a scripted accessibility service.

use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::Duration;

use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_device_contracts::IosDeviceForegroundProcess;
use trail_ios_shared::IosAutomationElementType;
use trail_runtime::{DeviceSessionConnection as _, PerceptionOutputConnection as _, PerceptionRequest};

use super::fake_phone::{APP, FakePhone};

const WEB_VIEW: u64 = 2;
const WEB_PROCESS: u32 = 99;

/// Each line of a payment page: its text, where it starts and how tall it is.
const PAGE: [(&str, f64, f64); 9] = [
    ("Pay with a code", 129.0, 29.0),
    ("Scan the code or copy it to finish the payment.", 165.0, 21.0),
    ("$ 123.45", 196.0, 40.0),
    ("Expires in 04:30", 246.0, 23.0),
    ("Copy code", 284.0, 48.0),
    ("Code copied", 347.0, 21.0),
    ("Payer name", 379.0, 48.0),
    ("Payer: none", 442.0, 21.0),
    ("Scroll down to find the button", 473.0, 1_200.0),
];

#[tokio::test]
async fn every_line_of_a_web_page_is_read() {
    let phone = FakePhone::new(vec![WEB_VIEW]);
    phone.services.script.lock().unwrap().foreground.push(IosDeviceForegroundProcess {
        name: "com.apple.WebKit.WebContent".to_owned(),
        is_application: false,
        ..IosDeviceForegroundProcess::new(WEB_PROCESS)
    });
    phone.ax.add(
        WEB_VIEW,
        FakeRemoteAxElement {
            frame: Some((0.0, 113.0, 402.0, 761.0)),
            automation_type: IosAutomationElementType::WebView.raw_value(),
            ..FakeRemoteAxElement::default()
        },
    );
    for (id, (text, y, height)) in (10..).zip(PAGE) {
        phone.ax.set_owner(id, i64::from(WEB_PROCESS));
        phone.ax.add(
            id,
            FakeRemoteAxElement {
                label: text.to_owned(),
                frame: Some((16.0, y, 300.0, height)),
                automation_type: IosAutomationElementType::StaticText.raw_value(),
                ..FakeRemoteAxElement::default()
            },
        );
    }
    phone.ax.set_hit(Some(Arc::new(|_, y| {
        (10..).zip(PAGE).find(|(_, (_, top, height))| (*top..top + height).contains(&y)).map(|(id, _)| id)
    })));

    let screen = phone.connection.capture_perception(&PerceptionRequest::new(APP).unwrap()).await.unwrap();

    let read: BTreeSet<_> = screen.nodes.iter().filter_map(|node| node.label.as_deref()).collect();
    assert_eq!(read, PAGE.iter().map(|(text, ..)| *text).collect());
    phone.connection.shutdown().await;
}

#[tokio::test(start_paused = true)]
async fn a_screen_known_from_before_takes_an_app_two_steps_to_answer() {
    let fields: Vec<u64> = (10..30).collect();
    let phone = FakePhone::new(fields.clone());
    for (row, id) in (0..).zip(fields) {
        phone.ax.add(
            id,
            FakeRemoteAxElement {
                label: format!("Field {id}"),
                frame: Some((16.0, 60.0 + 40.0 * f64::from(row), 300.0, 30.0)),
                automation_type: IosAutomationElementType::TextField.raw_value(),
                ..FakeRemoteAxElement::default()
            },
        );
    }
    let request = PerceptionRequest::new(APP).unwrap();
    let before = phone.connection.capture_perception(&request).await.unwrap();

    // The app opens its keyboard: it answers what waits between two steps of the animation.
    let step = Duration::from_secs(2);
    for transport in phone.ax.transports() {
        transport.answer_in_steps(step);
    }
    let started = tokio::time::Instant::now();
    let screen = phone.connection.capture_perception(&request).await.unwrap();

    assert_eq!((screen.nodes == before.nodes, started.elapsed()), (true, step * 2));
    phone.connection.shutdown().await;
}
