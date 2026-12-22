//! The screen reader of a device: whether it is on, its cursor and what it says.

use trail_api as api;
use trail_client_models::{
    ScreenReaderCommandResult, ScreenReaderCursorTarget, ScreenReaderReadKind, ScreenReaderReadResult,
    ScreenReaderStateResult,
};

use super::{Refusal, mapped, send};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn screen_reader_state(
        &self,
        device_id: &str,
        enabled: Option<bool>,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        self.change_screen_reader(device_id, enabled, None, None).await
    }

    pub async fn set_screen_reader_speech_rate(
        &self,
        device_id: &str,
        value: f64,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        self.change_screen_reader(device_id, None, Some(value), None).await
    }

    pub async fn set_screen_reader_caption_panel(
        &self,
        device_id: &str,
        shown: bool,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        self.change_screen_reader(device_id, None, None, Some(shown)).await
    }

    async fn change_screen_reader(
        &self,
        device_id: &str,
        enabled: Option<bool>,
        speech_rate: Option<f64>,
        caption_panel: Option<bool>,
    ) -> TrailClientResult<ScreenReaderStateResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::ScreenReaderStateRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            enabled,
            speech_rate,
            caption_panel,
        };
        mapped(send!(self, screen_reader_state, request))
    }

    pub async fn perform_screen_reader_command(
        &self,
        device_id: &str,
        command: api::ScreenReaderCommand,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        self.screen_reader_step(device_id, Some(command), None).await
    }

    pub async fn move_screen_reader_cursor(
        &self,
        device_id: &str,
        target: &ScreenReaderCursorTarget,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        self.screen_reader_step(device_id, None, Some(target.into())).await
    }

    async fn screen_reader_step(
        &self,
        device_id: &str,
        command: Option<api::ScreenReaderCommand>,
        move_to: Option<api::ScreenReaderCursorTarget>,
    ) -> TrailClientResult<ScreenReaderCommandResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::ScreenReaderCommandRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            command,
            move_to,
        };
        mapped(send!(self, screen_reader_command, request))
    }

    pub async fn read_screen_reader(
        &self,
        device_id: &str,
        read: api::ScreenReaderReadKind,
        since: Option<u64>,
    ) -> TrailClientResult<ScreenReaderReadResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::ScreenReaderReadRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            read,
            since: since.map(|since| i64::try_from(since).unwrap_or(i64::MAX)),
        };
        let requested = match read {
            api::ScreenReaderReadKind::Cursor => ScreenReaderReadKind::Cursor,
            api::ScreenReaderReadKind::Speech => ScreenReaderReadKind::Speech,
            api::ScreenReaderReadKind::Announcements => ScreenReaderReadKind::Announcements,
        };
        ScreenReaderReadResult::from_wire(send!(self, screen_reader_read, request), requested)
            .map_err(Refusal::into_client)
    }
}
