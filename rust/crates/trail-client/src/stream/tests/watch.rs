use trail_api::ClientKind;

use super::*;
use crate::{TrailClient, TrailClientConfiguration};

#[tokio::test]
async fn watch_screen_stream_rejects_an_empty_device_id_before_reaching_the_daemon() {
    let data = tempfile::tempdir().unwrap();
    let configuration = TrailClientConfiguration::new(data.path(), None);
    let client = TrailClient::new(configuration, ClientKind::Desktop, "desktop-watch-test");

    let error = client.watch_screen_stream("").await.unwrap_err();
    assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
}
