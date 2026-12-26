//! What a physical iPhone's screen reads as, over a scripted accessibility service.

use std::sync::Arc;
use std::time::Duration;

use trail_ios_device_accessibility::testing::FakeRemoteAxElement;
use trail_ios_device_accessibility::{IosDeviceAccessibilityTreeConnection as _, IosDeviceApplicationProcessLookup};
use trail_ios_device_contracts::IosDeviceForegroundProcess;
use trail_ios_shared::IosAutomationElementType;
use trail_runtime::{
    DeviceSessionConnection as _, PerceptionOutputConnection as _, PerceptionRequest, PlatformPerceptionObservation,
};

use super::fake_phone::{APP, FakePhone, ROOT};

const WEB_VIEW: u64 = 2;
const TAB: u64 = 3;
const WEB_PROCESS: u32 = 99;

/// What a web page shows: its text, and where it is (x, y, width, height).
type Drawn = (&'static str, (f64, f64, f64, f64));

const PAGE: [Drawn; 9] = [
    ("Pay with a code", (16.0, 129.0, 300.0, 29.0)),
    ("Scan the code or copy it to finish the payment.", (16.0, 165.0, 300.0, 21.0)),
    ("$ 123.45", (16.0, 196.0, 300.0, 40.0)),
    ("Expires in 04:30", (16.0, 246.0, 300.0, 23.0)),
    ("Copy code", (16.0, 284.0, 300.0, 48.0)),
    ("Code copied", (16.0, 347.0, 300.0, 21.0)),
    ("Payer name", (16.0, 379.0, 300.0, 48.0)),
    ("Payer: none", (16.0, 442.0, 300.0, 21.0)),
    ("Scroll down to find the button", (16.0, 473.0, 300.0, 1_200.0)),
];

fn drawn(kind: IosAutomationElementType, text: &str, frame: (f64, f64, f64, f64)) -> FakeRemoteAxElement {
    FakeRemoteAxElement {
        label: text.to_owned(),
        frame: Some(frame),
        automation_type: kind.raw_value(),
        ..FakeRemoteAxElement::default()
    }
}

/// An application with a bar at the bottom, and room for a web page over it.
fn browser() -> FakePhone {
    let phone = FakePhone::new(vec![TAB]);
    phone.ax.add(TAB, drawn(IosAutomationElementType::Button, "Tab", (0.0, 790.0, 402.0, 84.0)));
    phone
}

/// Opens `page` in the application, whose tree names what is in it when it is `listed`.
fn open_page(phone: &FakePhone, page: &'static [Drawn], listed: bool) {
    phone.services.script.lock().unwrap().foreground.push(IosDeviceForegroundProcess {
        name: "com.apple.WebKit.WebContent".to_owned(),
        is_application: false,
        ..IosDeviceForegroundProcess::new(WEB_PROCESS)
    });
    let lines = (10..).zip(page);
    let named = lines.clone().filter(|_| listed).map(|(id, _)| id);
    let children = [WEB_VIEW].into_iter().chain(named).chain([TAB]).collect();
    phone.ax.update(ROOT, |root| root.children = children);
    phone.ax.add(WEB_VIEW, drawn(IosAutomationElementType::WebView, "", (0.0, 113.0, 402.0, 677.0)));
    for (id, (text, frame)) in lines {
        phone.ax.set_owner(id, i64::from(WEB_PROCESS));
        phone.ax.add(id, drawn(IosAutomationElementType::StaticText, text, *frame));
    }
    // A place with nothing in it answers what is nearest to it, as on the phone.
    phone.ax.set_hit(Some(Arc::new(move |x, y| {
        if y >= 790.0 {
            return Some(TAB);
        }
        let away = |(left, top, width, height): (f64, f64, f64, f64)| {
            let across = (left - x).max(x - left - width).max(0.0);
            across.hypot((top - y).max(y - top - height).max(0.0))
        };
        let near = (10..).zip(page).map(|(id, (_, frame))| (id, away(*frame))).filter(|(_, away)| *away <= 100.0);
        near.min_by(|(_, a), (_, b)| a.total_cmp(b)).map(|(id, _)| id)
    })));
}

async fn read(phone: &FakePhone) -> PlatformPerceptionObservation {
    phone.connection.capture_perception(&PerceptionRequest::new(APP).unwrap()).await.unwrap()
}

fn texts(screen: &PlatformPerceptionObservation) -> Vec<&str> {
    screen.nodes.iter().filter_map(|node| node.label.as_deref()).collect()
}

#[tokio::test]
async fn a_system_dialog_is_read_before_the_covered_application_and_leaves_with_its_buttons() {
    use IosAutomationElementType as Type;
    let phone = browser();
    let system = 51;
    phone.services.script.lock().unwrap().foreground.push(IosDeviceForegroundProcess {
        real_app_name: "/System/Library/CoreServices/SpringBoard.app/SpringBoard".to_owned(),
        is_application: false,
        ..IosDeviceForegroundProcess::new(system)
    });
    let owner = IosDeviceApplicationProcessLookup::SPRING_BOARD;
    phone.ax.set_app_root(10, Some(i64::from(system)));
    phone.ax.add(
        10,
        FakeRemoteAxElement { children: vec![11, 12, 13], ..drawn(Type::Application, "", (0.0, 0.0, 402.0, 874.0)) },
    );
    phone.ax.add(11, drawn(Type::StaticText, "Allow Example App to paste?", (60.0, 330.0, 280.0, 40.0)));
    phone.ax.add(12, drawn(Type::Button, "Allow Paste", (60.0, 500.0, 280.0, 48.0)));
    phone.ax.add(13, drawn(Type::Button, "Don't Allow Paste", (60.0, 550.0, 280.0, 48.0)));
    for id in 10..=13 {
        phone.ax.set_owner(id, i64::from(system));
    }
    // Only a button answers, away from the middle. Reading the app first would fail.
    phone.ax.set_hit(Some(Arc::new(|_, y| (500.0..548.0).contains(&y).then_some(12))));
    phone.ax.update(ROOT, |root| root.is_visible = false);
    let screen = read(&phone).await;
    assert_eq!(screen.nodes[0].system_owner.as_deref(), Some(owner));
    assert_eq!(texts(&screen), ["Allow Example App to paste?", "Allow Paste", "Don't Allow Paste"]);
    let tree = phone.connection.read_accessibility_tree(Some(APP)).await.unwrap();
    assert_eq!(tree.application_id, owner);
    assert_eq!(tree.nodes.iter().filter_map(|node| node.label.as_deref()).collect::<Vec<_>>(), texts(&screen));
    // A hit from a disappearing dialog can outlive its contents.
    phone.ax.update(10, |root| root.children.clear());
    phone.ax.update(ROOT, |root| root.is_visible = true);
    assert_eq!(texts(&read(&phone).await), ["Tab"]);
    phone.ax.set_hit(None);
    let tree = phone.connection.read_accessibility_tree(Some(APP)).await.unwrap();
    assert_eq!(tree.application_id, APP);
    phone.connection.shutdown().await;
}

#[tokio::test]
async fn a_web_page_is_read_with_the_application_that_shows_it() {
    let phone = browser();
    // The application is known from before the page opens.
    assert_eq!(texts(&read(&phone).await), ["Tab"]);
    open_page(&phone, &PAGE, true);
    let screen = read(&phone).await;
    let lines: Vec<_> = PAGE.iter().map(|(text, _)| *text).chain(["Tab"]).collect();
    assert_eq!((texts(&screen), screen.truncated), (lines, false));

    // What draws the page is known from the first time.
    let asked = || (*phone.services.calls.lock().unwrap(), phone.ax.hit_points().len());
    let (lists, points) = asked();
    assert_eq!(read(&phone).await, screen);
    assert_eq!(asked().0, lists);
    assert!(asked().1 - points < 10);
    phone.connection.shutdown().await;
}

#[tokio::test]
async fn every_line_of_a_web_page_missing_from_the_tree_is_read() {
    let phone = browser();
    open_page(&phone, &PAGE, false);
    let screen = read(&phone).await;
    let lines: Vec<_> = ["Tab"].into_iter().chain(PAGE.iter().map(|(text, _)| *text)).collect();
    assert_eq!((texts(&screen), screen.truncated), (lines, true));
    phone.connection.shutdown().await;
}

#[tokio::test]
async fn what_is_beside_the_middle_of_a_web_page_is_read() {
    const COLUMNS: [Drawn; 12] = [
        ("Order", (150.0, 130.0, 100.0, 20.0)),
        // The middle of the page answers only the one that is nearer to it.
        ("Items", (16.0, 200.0, 90.0, 20.0)),
        ("$ 6", (310.0, 200.0, 76.0, 20.0)),
        ("Fee", (16.0, 220.0, 90.0, 20.0)),
        ("$ 1", (310.0, 220.0, 76.0, 20.0)),
        ("Tax", (16.0, 240.0, 90.0, 20.0)),
        ("$ 3", (310.0, 240.0, 76.0, 20.0)),
        ("Total", (16.0, 260.0, 90.0, 20.0)),
        ("$ 10", (310.0, 260.0, 76.0, 20.0)),
        ("Cancel", (16.0, 400.0, 70.0, 44.0)),
        ("Pay", (290.0, 400.0, 96.0, 44.0)),
        // Too far from it for an answer.
        ("Help", (350.0, 640.0, 36.0, 44.0)),
    ];
    let phone = browser();
    open_page(&phone, &COLUMNS, false);
    let screen = read(&phone).await;
    let read: Vec<_> = ["Tab"].into_iter().chain(COLUMNS.iter().map(|(text, _)| *text)).collect();
    assert_eq!(texts(&screen), read);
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
