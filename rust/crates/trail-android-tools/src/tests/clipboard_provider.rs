use trail_base::TrailErrorCode;
use trail_tools::{ToolCapabilityStatus, ToolOperationAvailability};

use super::support::{FakeRunner, Session, provider_without_sdk, toolbox};

#[tokio::test]
async fn unicode_round_trips_through_the_sessions_runner() {
    let session = Session::open().await;
    let toolbox = toolbox(provider_without_sdk());
    let text = "Olá 👩🏽‍💻\n東京\u{0}fim";

    let write = toolbox.write_clipboard(text, session.handle.access()).await.unwrap();
    let read = toolbox.read_clipboard(session.handle.access()).await.unwrap();

    assert_eq!(write.byte_count, text.len());
    assert_eq!(read.text, text);
    assert_eq!(read.session_id, session.handle.access().session_id());
}

#[tokio::test]
async fn a_mismatched_write_confirmation_is_a_protocol_error() {
    let session = Session::open_with(FakeRunner { write_count_adjustment: 1, ..FakeRunner::default() }).await;
    let toolbox = toolbox(provider_without_sdk());

    let error = toolbox.write_clipboard("abc", session.handle.access()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
}

#[test]
fn the_runner_owns_the_clipboard_so_it_is_ready_without_adb() {
    let clipboard = provider_without_sdk().clipboard_capability(true, true);

    assert_eq!(clipboard.status, ToolCapabilityStatus::Ready);
    let ids: Vec<&str> = clipboard.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(ids, ["read", "write"]);
    assert!(clipboard.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
}

#[test]
fn write_is_degraded_when_the_bounded_guest_write_is_not_proven() {
    let clipboard = provider_without_sdk().clipboard_capability(true, false);

    assert_eq!(clipboard.status, ToolCapabilityStatus::Degraded);
    let operation = |id: &str| -> &ToolOperationAvailability {
        clipboard.operations.iter().find(|operation| operation.id == id).unwrap()
    };
    assert_eq!(operation("read").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation("write").status, ToolCapabilityStatus::Unavailable);
    assert_eq!(
        operation("write").diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some("android_clipboard_write_unavailable")
    );
}
