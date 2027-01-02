use std::fs;

use serde_json::json;
use sha2::{Digest, Sha256};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::TcpListener;
use trail_base::TrailErrorCode;
use trail_instance::Drawing;

use super::*;
use crate::storage::VERSION;

const APP: &str = "com.example.app";
const INFO: &str = r#"{"rev":83,"display":{"width":1080,"height":2340,"density":2.75},"windows":[]}"#;
const REFUSAL: &str = "error: this control channel wants `auth TOKEN` first (--control-token-file)\n";

#[test]
fn projects_accessibility_pixels_and_clamps_the_physical_edge() {
    let display = surface::display(INFO).unwrap().1;
    assert_eq!(display.pixels(NormalizedPoint::new(1., 1.).unwrap()), (1079, 2339));
    assert_eq!(display.pixels(NormalizedPoint::new(0.25, 0.5).unwrap()), (270, 1170));
    let tree = json!({"count":3,"nodes":[
        {"id":"c2","role":"Button","testTag":"modal-dismiss.entry","resId":"com.example.app:id/button",
         "bounds":[55,110,330,220],"clickable":true,"field":false,"enabled":true,"desc":"Details"},
        {"id":"v3","role":"EditText","resId":"com.example.app:id/passcode","bounds":[55,330,330,440],
         "clickable":true,"field":true,"enabled":false,"hint":"Passcode"},
        {"id":"v4","role":"TextView","bounds":[0,2500,480,2600],"clickable":false,"field":false,"enabled":true,"text":"Outside"}
    ]});
    let structure = concat!(
        "0\tButton\tbutton\tcv\t55,110,330,220\tDetails\t\t\tc2\u{1e}",
        "0\tEditText\tpasscode\tepdv\t55,330,330,440\t\t\tPasscode\tv3\u{1e}",
        "0\tTextView\t\tv\t0,2500,480,2600\tOutside\t\t\tv4\u{1e}"
    );
    let (surface, _) = surface::projected(APP, display, 83, &tree.to_string(), structure, &[]).unwrap();
    let nodes = &surface.observation.nodes;
    assert_eq!(surface.revision, 83);
    assert_eq!(nodes.len(), 3);
    assert_eq!(nodes[1].accessibility_identifier.as_deref(), Some("modal-dismiss.entry"));
    assert_eq!(nodes[1].frame_in_screen_points.width, 100.);
    assert_eq!(nodes[1].frame_in_screen_points.height, 40.);
    assert_eq!(nodes[2].accessibility_identifier.as_deref(), Some("passcode"));
    assert!(nodes[2].value.is_none());
    assert_eq!(nodes[2].role, trail_runtime::PerceptionRole::SecureTextField);
    assert!(!nodes[2].enabled);
}

#[test]
fn refuses_missing_revisions_malformed_geometry_and_partial_replies() {
    assert_eq!(surface::display(INFO).unwrap().0, 83);
    for info in [
        INFO.replace("1080", "0"),
        INFO.replace("2.75", "NaN"),
        INFO.replace("rev", "frame"),
        INFO.replace("1080", r#"1080,"width":111"#),
    ] {
        assert!(surface::display(&info).is_err());
    }
    let display = surface::display(INFO).unwrap().1;
    assert!(surface::projected(APP, display, 0, r#"{"count":1,"nodes":[]}"#, "", &[]).is_err());
}

#[test]
fn the_launcher_the_runtime_and_the_release_are_checked_before_starting() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let work = root.join("work");
    fs::create_dir(&work).unwrap();
    fs::write(work.join("release"), format!("{VERSION}\n")).unwrap();
    fs::write(work.join("apksim.jar"), b"runtime").unwrap();
    fs::write(root.join("apksim"), b"launcher").unwrap();
    let package = Package {
        binary: root.join("apksim"),
        launcher: format!("{:x}", Sha256::digest(b"launcher")),
        jar: format!("{:x}", Sha256::digest(b"runtime")),
    };
    assert_eq!(package.verify().unwrap(), VERSION);
    let patch = format!("{}.99", VERSION.rsplit_once('.').unwrap().0);
    fs::write(work.join("release"), format!("{patch}\n")).unwrap();
    assert_eq!(package.verify().unwrap(), patch);
    fs::write(work.join("release"), "0.0.0\n").unwrap();
    let error = package.verify().unwrap_err();
    assert_eq!(error.detail_value("reason"), Some("android_engine_version"));
    assert_eq!(error.detail_value("found"), Some("0.0.0"));
    assert_eq!(error.detail_value("minimum"), Some(VERSION));
    fs::write(work.join("release"), VERSION).unwrap();
    assert!(package.verify().is_err());
    fs::write(work.join("release"), format!("{VERSION}\n")).unwrap();
    fs::write(work.join("apksim.jar"), b"changed").unwrap();
    assert!(package.verify().is_err());
    fs::write(work.join("apksim.jar"), b"runtime").unwrap();
    fs::write(root.join("apksim"), b"changed").unwrap();
    assert!(package.verify().is_err());
}

#[test]
fn refuses_linked_output_and_an_untrusted_recovery_directory() {
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir().unwrap();
    let file = root.path().join("owner.json");
    let link = root.path().join("output");
    let record =
        json!({"name":"../other","root":root.path(),"token":"b".repeat(64),"volume":0,"inode":1,"process":null});
    DaemonSecureFile::write_atomically(&serde_json::to_vec(&record).unwrap(), &file).unwrap();
    symlink(&file, &link).unwrap();
    assert!(storage::read(&link, 1024).is_err());
    assert!(Journal::load(file.clone()).is_err());
    assert!(file.is_file());
}

async fn accept(listener: &TcpListener, dialogue: &[(&str, &str)]) {
    let (socket, _) = listener.accept().await.unwrap();
    let mut socket = BufReader::new(socket);
    for (cmd, reply) in dialogue {
        let mut line = String::new();
        socket.read_line(&mut line).await.unwrap();
        assert_eq!(line, format!("{cmd}\n"));
        socket.get_mut().write_all(reply.as_bytes()).await.unwrap();
    }
}

#[tokio::test]
async fn refuses_a_control_channel_without_authentication() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let ((), result) = tokio::join!(accept(&listener, &[("ping", "pong\n")]), Channel::authenticate(port, "test"));
    assert_eq!(result.err().unwrap().code, TrailErrorCode::RunnerIncompatible);
}

#[tokio::test]
async fn losing_the_touch_reply_reports_an_unknown_outcome_without_replaying() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        accept(&listener, &[("auth test", "ok\n"), ("checked ping", "ok pong\n"), ("checked tap 20 91", "ok ")]).await;
    };
    let client = async {
        let mut channel = Channel::authenticate(port, "test").await.unwrap();
        channel.tap(20, 91).await.unwrap_err()
    };
    let ((), error) = tokio::join!(server, client);
    assert_eq!(error.code, TrailErrorCode::ActionOutcomeUnknown);
}

#[test]
fn rejects_a_recovery_journal_for_another_scratch_directory() {
    let parent = tempfile::tempdir().unwrap();
    let file = parent.path().join("owner.json");
    let record =
        json!({"name":"a".repeat(32),"root":parent.path(),"token":"b".repeat(64),"volume":0,"inode":1,"process":null});
    DaemonSecureFile::write_atomically(&serde_json::to_vec(&record).unwrap(), &file).unwrap();
    assert!(Journal::load(file.clone()).is_err());
    assert!(file.is_file());
}

#[test]
fn text_is_exactly_one_command_even_with_whitespace_and_unicode() {
    assert_eq!(input::type_command(" a\né ").unwrap(), "type64 IGEKw6kg");
    for invalid in ["", "\0", &"x".repeat(2049)] {
        assert!(input::type_command(invalid).is_err());
    }
}

#[tokio::test]
async fn video_packet_is_big_endian_bounded_and_bound_to_the_display() {
    let geometry = surface::display(INFO).unwrap().1.geometry;
    let mut packet = 26_u32.to_be_bytes().to_vec();
    packet.extend(1080_u32.to_be_bytes());
    packet.extend(2340_u32.to_be_bytes());
    packet.extend(123_u64.to_be_bytes());
    packet.extend(4_u32.to_be_bytes());
    packet.extend([1, 0, 0, 0, 1, 0x65]);
    let frame = video::packet(&mut packet.as_slice(), geometry).await.unwrap();
    assert!(frame.keyframe);
    assert_eq!(frame.annex_b, [0, 0, 0, 1, 0x65]);
    let mut turned = packet.clone();
    turned[4..8].copy_from_slice(&2340_u32.to_be_bytes());
    turned[8..12].copy_from_slice(&1080_u32.to_be_bytes());
    let changed = video::packet(&mut turned.as_slice(), geometry).await.unwrap();
    assert_eq!(changed.geometry.viewport_in_screen_points.width, geometry.viewport_in_screen_points.height);
    turned[24] = 0;
    assert!(video::packet(&mut turned.as_slice(), geometry).await.is_err());
    packet[7] ^= 1;
    assert!(video::packet(&mut packet.as_slice(), geometry).await.is_err());
    assert!(video::packet(&mut [255_u8; 4].as_slice(), geometry).await.is_err());
}

#[tokio::test(start_paused = true)]
async fn a_stalled_partial_video_packet_times_out() {
    let geometry = surface::display(INFO).unwrap().1.geometry;
    let (mut reader, mut writer) = tokio::io::duplex(8);
    writer.write_all(&[0]).await.unwrap();
    assert!(video::packet(&mut reader, geometry).await.is_err());
}

#[tokio::test]
async fn a_rejected_token_never_reaches_a_control_command() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        accept(&listener, &[("auth test", "error: authentication failed\n")]).await;
    };
    let ((), result) = tokio::join!(server, Channel::authenticate(port, "test"));
    assert_eq!(result.err().unwrap().code, TrailErrorCode::RunnerIncompatible);
}

#[tokio::test]
async fn reads_a_new_display_only_when_the_revision_changes() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        let first = format!("ok {INFO}\n");
        let next = format!("ok {}\n", INFO.replace("83", "84").replace("1080", "1200"));
        accept(
            &listener,
            &[
                ("auth test", "ok\n"),
                ("checked ping", "ok pong\n"),
                ("checked ui tree", &first),
                ("checked ui rev", "ok {\"rev\":83}\n"),
                ("checked ui rev", "ok {\"rev\":84}\n"),
                ("checked ui tree", &next),
            ],
        )
        .await;
    };
    let client = async {
        let mut channel = Channel::authenticate(port, "test").await.unwrap();
        let first = channel.screen().await.unwrap();
        assert_eq!(channel.screen().await.unwrap(), first);
        let next = channel.screen().await.unwrap();
        assert_eq!(next.0, 84);
        assert_ne!(next.1, first.1);
    };
    tokio::join!(server, client);
}

#[tokio::test]
async fn layout_churn_invalidates_a_read_but_never_retries_a_touch() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        let tree = format!("ok {INFO}\n");
        let changed = ("checked ui rev", "ok {\"rev\":84}\n");
        let nodes = ("checked ui find visible=true limit=4096", "ok {\"count\":0,\"nodes\":[]}\n");
        let app = ("checked sysbars", "ok status=50 nav=30 hidden=none\n");
        let read = ("checked ui tree", tree.as_str());
        accept(
            &listener,
            &[
                ("auth test", "ok\n"),
                ("checked ping", "ok pong\n"),
                read,
                nodes,
                ("checked nodes tree ids", "ok \n"),
                app,
                changed,
                changed,
                read,
                nodes,
                ("checked nodes tree ids", "ok \n"),
                app,
                changed,
                changed,
                read,
                nodes,
                ("checked nodes tree ids", "ok \n"),
                app,
                changed,
                ("checked ui rev", "ok {\"rev\":83}\n"),
                nodes,
                ("checked nodes tree ids", "ok \n"),
                app,
                ("checked ui rev", "ok {\"rev\":83}\n"),
                ("checked ui rev", "ok {\"rev\":83}\n"),
                nodes,
                ("checked nodes tree ids", "ok \n"),
                ("checked ui at 540 1170", "ok {\"id\":null}\n"),
                ("checked sysbars", "ok status=50 nav=30 hidden=home\n"),
                ("checked ui rev", "ok {\"rev\":83}\n"),
            ],
        )
        .await;
    };
    let client = async {
        let mut channel = Channel::authenticate(port, "test").await.unwrap();
        let err = surface::observe(APP, &mut channel).await.err().unwrap();
        assert_eq!(err.code, TrailErrorCode::ObservationStale);
        assert!(err.retryable);
        let blank = surface::observe(APP, &mut channel).await.unwrap();
        assert_eq!((blank.revision, blank.observation.nodes.len()), (83, 1));
        channel.name = Some("Example App".to_owned());
        let center = NormalizedPoint::new(0.5, 0.5).unwrap();
        let (home, hit) = surface::inspect(APP, &mut channel, Some(center)).await.unwrap();
        let button = &home.observation.nodes[hit.unwrap()];
        assert_eq!(button.label.as_deref(), Some("Example App"));
        assert_eq!(button.accessibility_identifier.as_deref(), Some("apksim.home.app"));
        assert_eq!(button.frame_in_screen_points, home.observation.geometry.viewport_in_screen_points);
        assert_eq!(surface::stale_input().code, TrailErrorCode::TargetNotActionable);
        assert!(!surface::stale_input().retryable);
    };
    tokio::join!(server, client);
}

#[test]
fn the_selector_and_accessibility_walk_keep_scroll_and_secure_children_in_order() {
    let display = surface::display(INFO).unwrap().1;
    let tree = json!({"count":5,"nodes":[
        {"id":"v1","role":"View","bounds":[0,0,900,800],"clickable":false,"field":false,"enabled":true,
            "actions":["scroll"]},
        {"id":"v2","role":"View","bounds":[0,0,900,800],"clickable":false,"field":false,"enabled":true},
        {"id":"c4","role":"Switch","bounds":[40,50,90,120],"clickable":true,"field":false,"enabled":true,
            "testTag":"item.toggle"},
        {"id":"c5","role":"EditText","bounds":[100,120,250,165],"clickable":true,"field":true,"enabled":true,
            "testTag":"item.pin","text":"hidden"},
        {"id":"v6","role":"ScrollView","bounds":[0,810,900,1500],"clickable":false,"field":false,"enabled":true}
    ]})
    .to_string();
    let walk = concat!(
        "0\tView\t\tv\t0,0,900,800\t\t\t\tv1\u{1e}",
        "1\tView\t\tv\t0,0,900,800\t\t\t\tv2\u{1e}",
        "2\tView\t\t\t0,0,0,0\t\t\t\tv3\u{1e}",
        "3\tSwitch\t\tvckK\t40,50,90,120\t\t\t\tc4\u{1e}",
        "1\tEditText\t\tvep\t100,120,250,165\thidden\t\t\tc5\u{1e}",
        "0\tScrollView\t\tvs\t0,810,900,1500\t\t\t\tv6\u{1e}"
    );
    let (result, hit) =
        surface::projected(APP, display, 83, &tree, walk, &["v1".into(), "v2".into(), "c4".into()]).unwrap();
    let nodes = &result.observation.nodes;
    assert_eq!(nodes.len(), 5);
    assert_eq!(nodes[1].scrollable, Some(true));
    assert_eq!(hit, Some(2));
    assert_eq!(nodes[2].parent_index, Some(1));
    assert_eq!(nodes[2].checkable, Some(true));
    assert_eq!(nodes[2].checked, Some(true));
    assert_eq!(nodes[3].parent_index, Some(1));
    assert_eq!(nodes[3].role, trail_runtime::PerceptionRole::SecureTextField);
    assert!(nodes[3].label.is_none() && nodes[3].value.is_none());
    assert_eq!(nodes[4].parent_index, Some(0));
    assert_eq!(nodes[4].scrollable, Some(true));
    assert_eq!(nodes[4].role, trail_runtime::PerceptionRole::ScrollView);
}

#[test]
fn accessibility_records_from_another_layout_do_not_supply_targets() {
    let display = surface::display(INFO).unwrap().1;
    let selector = json!({"count":1,"nodes":[
        {"id":"c1","role":"Button","bounds":[10,20,110,80],"clickable":true,"field":false,"enabled":true}
    ]})
    .to_string();
    let record = "0\tButton\t\tcv\t10,20,110,80\t\t\t\tc1\u{1e}";
    for stale in [String::new(), record.replace("c1", "c2"), record.replace("10,20", "20,20"), record.repeat(2)] {
        let result = surface::projected(APP, display.clone(), 83, &selector, &stale, &[]);
        assert!(matches!(result, Err(e) if e.code == TrailErrorCode::ObservationStale));
    }
    for invalid in ["1\tView\t\tv", "0\tView\t\tv\t1,2,3,4", "0\tView\t\tv\t1,2,3,4,5\t\t\t\tc1"] {
        assert!(surface::projected(APP, display.clone(), 83, &selector, invalid, &[]).is_err());
    }
}

#[tokio::test]
async fn replacement_selects_the_document_before_a_single_write_or_delete() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        let end = ("checked key MOVE_END 1 ctrl", "ok ok\n");
        let select = ("checked key MOVE_HOME 1 ctrl shift", "ok ok\n");
        accept(
            &listener,
            &[
                ("auth test", "ok\n"),
                ("checked ping", "ok pong\n"),
                end,
                select,
                ("checked type64 IGEKw6kg", "ok ok\n"),
                end,
                select,
                ("checked key DEL", "ok ok\n"),
                ("checked key A 1 ctrl", "ok ok\n"),
                ("checked key DEL", "ok ok\n"),
                end,
                (select.0, ""),
            ],
        )
        .await;
    };
    let client = async {
        let mut channel = Channel::authenticate(port, "test").await.unwrap();
        assert_eq!(
            channel.replace_focused(surface::Editor::View, "a\0").await.unwrap_err().code,
            TrailErrorCode::InvalidArgument
        );
        channel.replace_focused(surface::Editor::View, " a\né ").await.unwrap();
        channel.replace_focused(surface::Editor::View, "").await.unwrap();
        channel.replace_focused(surface::Editor::Virtual, "").await.unwrap();
        assert_eq!(
            channel.replace_focused(surface::Editor::View, "b").await.unwrap_err().code,
            TrailErrorCode::ActionOutcomeUnknown
        );
    };
    tokio::join!(server, client);
}

#[test]
fn editor_selection_uses_the_accessibility_provider_at_the_grounded_point() {
    use surface::Editor::*;
    let field = |id: &str, x: u32| {
        json!({"id":id, "role":"EditText", "bounds":[x,20,x+100,120],
        "clickable":true,"enabled":true,"field":true})
    };
    let fields = json!({"count":3,"nodes":[field("v5",10),field("c71",110),field("v4:19",210)]}).to_string();
    assert_eq!(surface::editor_at(&fields, 109, 30).unwrap(), View);
    assert_eq!(surface::editor_at(&fields, 110, 30).unwrap(), Virtual);
    assert_eq!(surface::editor_at(&fields, 230, 30).unwrap(), Virtual);
    assert!(surface::editor_at(&fields, 40, 120).is_err());
    assert!(surface::editor_at(&fields.replace("v5", "unknown"), 40, 30).is_err());
    let overlap = json!({"count":2,"nodes":[field("v5",10),field("c17",20)]});
    assert_eq!(surface::editor_at(&overlap.to_string(), 50, 30).unwrap_err().code, TrailErrorCode::TargetNotActionable);
}

#[tokio::test]
async fn a_redraw_allows_only_explicit_motion_on_the_same_complete_screen() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let items = r#"{"count":1,"nodes":[{"id":"c2","role":"Button","bounds":[55,110,330,220],"clickable":true,"field":false,"enabled":true,"desc":"Details"}]}"#;
    let structure = "0\tButton\t\tcv\t55,110,330,220\tDetails\t\t\tc2\u{1e}";
    let server = async {
        accept(&listener, &[("ping", REFUSAL)]).await;
        let tree = format!("ok {INFO}\n");
        let nodes = format!("ok {items}\n");
        let parents = format!("ok {structure}\n");
        let revision = ("checked ui rev", "ok {\"rev\":83}\n");
        let read = [
            revision,
            ("checked ui find visible=true limit=4096", nodes.as_str()),
            ("checked nodes tree ids", parents.as_str()),
            revision,
        ];
        let mut dialogue =
            vec![("auth test", "ok\n"), ("checked ping", "ok pong\n"), ("checked ui tree", tree.as_str())];
        dialogue.extend(read);
        dialogue.extend([revision, revision, revision]);
        dialogue.extend(read);
        accept(&listener, &dialogue).await;
    };
    let client = async {
        use gestures::gesture_display;
        use trail_instance::Gesture;
        let mut channel = Channel::authenticate(port, "test").await.unwrap();
        let display = surface::display(INFO).unwrap().1;
        let (mut view, _) = surface::projected(APP, display.clone(), 82, items, structure, &[]).unwrap();
        let start = NormalizedPoint::new(0.5, 0.7).unwrap();
        let swipe = Gesture::Swipe(start, NormalizedPoint::new(0.5, 0.3).unwrap(), 200);
        assert_eq!(gesture_display(&mut channel, &view, &swipe).await.unwrap(), display);
        let tap = Gesture::DoubleTap(start);
        assert_eq!(
            gesture_display(&mut channel, &view, &tap).await.unwrap_err().code,
            TrailErrorCode::TargetNotActionable
        );
        view.observation.truncated = true;
        assert!(gesture_display(&mut channel, &view, &swipe).await.is_err());
        view.observation.truncated = false;
        view.observation.nodes[1].label = Some("Confirm".into());
        assert_eq!(
            gesture_display(&mut channel, &view, &swipe).await.unwrap_err().code,
            TrailErrorCode::TargetNotActionable
        );
    };
    tokio::join!(server, client);
}

#[tokio::test]
async fn an_app_nobody_watches_goes_back_to_drawing_less_even_after_a_lost_reply() {
    let listener = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
    let drawing = drawing::control(listener.local_addr().unwrap().port(), "test".into());
    // The engine already draws at this rate: nothing is sent.
    drawing.set(Drawing::UNWATCHED).await.unwrap();
    let command = async |command: &str, reply: &str| {
        accept(&listener, &[("ping", REFUSAL)]).await;
        accept(&listener, &[("auth test", "ok\n"), ("checked ping", "ok pong\n"), (command, reply)]).await;
    };
    let ((), lost) = tokio::join!(command("checked maxfps 60", "ok "), drawing.set(Drawing::WATCHED));
    assert!(lost.is_err());
    drawing.request(Drawing::UNWATCHED);
    command("checked maxfps 30", "ok maxfps 30\n").await;
    // Waits for the change in progress, and finds nothing left to send.
    drawing.set(Drawing::UNWATCHED).await.unwrap();
}
