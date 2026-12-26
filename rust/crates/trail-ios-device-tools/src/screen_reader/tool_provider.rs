//! The screen reader capability as the toolbox sees it.

use std::future::Future;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::{EventStream, TrailResult};
use trail_device::{DiagnosticField, PhysicalDeviceDiagnostic};
use trail_ios_device_accessibility::IosDeviceVoiceOverSpeech;
use trail_ios_device_contracts::{IosDeviceCallKind, IosDeviceStateToolsConnection};
use trail_ios_device_diagnostics::{
    IosDeviceCallError, IosDeviceMissingService, IosDeviceStateToolsErrors, IosDeviceToolCall,
};
use trail_runtime::ScreenReaderState;
use trail_tools::{
    AccessibilityToolProvider, ApplicationAnnouncementsProviderPayload, ScreenReaderCommand,
    ScreenReaderCommandDispatch, ScreenReaderCursor, ScreenReaderCursorMatch, ScreenReaderCursorTarget,
    ScreenReaderOperation, ScreenReaderSpeechChangeObserving, ScreenReaderSpeechMark,
    ScreenReaderSpeechProviderPayload, ScreenReaderToolProvider, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolOperationAvailability, ToolSessionContext,
};

use super::{
    IosDeviceConnectionInput, IosDeviceScreenReaderError, IosDeviceScreenReaderReading, IosDeviceScreenReaderSent,
    IosDeviceScreenReaderTiming, IosDeviceVoiceOverActions, IosDeviceVoiceOverGestures,
};
use crate::change_guard::IosDeviceSessionChangeGuard;
use crate::state_capabilities::IosDeviceStateCapabilities;
use crate::tool_provider::IosDeviceToolsProvider;

impl IosDeviceStateCapabilities {
    /// `state`, `enable`, `disable`, all 16 commands, `cursorRead`, `speechRead` and
    /// `announcementsRead` (from VoiceOver's log) are ready; `cursorMove` is ready only where
    /// VoiceOver reads host touches (iOS 27+); the speech stream has no channel on a physical
    /// iPhone.
    pub fn screen_reader(voice_over_reads_host_touch: bool) -> ToolCapabilityAvailability {
        let unsupported = PhysicalDeviceDiagnostic::PhysicalUnsupported
            .diagnostic_with_fields(vec![DiagnosticField::new("capability", ToolCapabilityId::ScreenReader.as_str())]);
        let mut ready: Vec<String> = [
            ScreenReaderOperation::STATE,
            ScreenReaderOperation::ENABLE,
            ScreenReaderOperation::DISABLE,
            ScreenReaderOperation::CURSOR_READ,
            ScreenReaderOperation::SPEECH_READ,
            ScreenReaderOperation::ANNOUNCEMENTS_READ,
        ]
        .into_iter()
        .map(str::to_owned)
        .collect();
        let mut missing = Vec::new();
        if voice_over_reads_host_touch {
            ready.push(ScreenReaderOperation::CURSOR_MOVE.to_owned());
        } else {
            missing.push(ScreenReaderOperation::CURSOR_MOVE);
        }
        ready.extend(ScreenReaderCommand::ALL.iter().map(|command| ScreenReaderOperation::command(*command)));
        missing.push(ScreenReaderOperation::SPEECH_STREAM);
        let operations = ready
            .into_iter()
            .map(|operation| ToolOperationAvailability::new(operation, ToolCapabilityStatus::Ready, None))
            .chain(missing.into_iter().map(|operation| {
                ToolOperationAvailability::new(operation, ToolCapabilityStatus::Unavailable, Some(unsupported.clone()))
            }))
            .collect();
        ToolCapabilityAvailability::new(
            ToolCapabilityId::ScreenReader,
            ToolCapabilityStatus::Degraded,
            operations,
            Some(unsupported),
        )
    }
}

/// A borrow of the connection for a read of the screen reader.
async fn read<T, F, Fut>(context: &ToolSessionContext, operation: &str, body: F) -> TrailResult<T>
where
    F: FnOnce(Arc<dyn IosDeviceStateToolsConnection>) -> Fut,
    Fut: Future<Output = Result<T, IosDeviceCallError>>,
{
    IosDeviceToolCall::state(
        context,
        ToolCapabilityId::ScreenReader,
        operation,
        IosDeviceMissingService::OsVersion,
        IosDeviceCallKind::Read,
        body,
    )
    .await
}

/// A borrow of the connection around an input to VoiceOver.
async fn input<T, F, Fut>(context: &ToolSessionContext, operation: &str, body: F) -> TrailResult<T>
where
    F: FnOnce(Arc<dyn IosDeviceStateToolsConnection>) -> Fut,
    Fut: Future<Output = Result<T, IosDeviceScreenReaderError>>,
{
    let device_id = context.device_id();
    IosDeviceToolCall::run(
        &context.access,
        |error| match error {
            IosDeviceScreenReaderError::Input(failure) => {
                IosDeviceToolsProvider::map_input_failure(&failure, operation, device_id)
            }
            IosDeviceScreenReaderError::Call(error) => IosDeviceStateToolsErrors::map(
                error,
                ToolCapabilityId::ScreenReader,
                operation,
                IosDeviceMissingService::OsVersion,
                device_id,
                IosDeviceCallKind::Change,
            ),
        },
        body,
    )
    .await
}

/// What VoiceOver said after a sent input, then the screen viewport its cursor is placed in. Runs
/// after the device's order is released: the reader is the connection generation's, not the call's.
async fn observe(
    sent: IosDeviceScreenReaderSent,
    context: &ToolSessionContext,
    operation: &str,
) -> TrailResult<IosDeviceScreenReaderReading> {
    let reading = sent.observe().await;
    if reading.cursor_after.is_none() {
        return Ok(reading);
    }
    input(context, operation, |connection| async move { Ok(reading.with_viewport(connection.as_ref()).await) }).await
}

#[async_trait]
impl ScreenReaderToolProvider for IosDeviceToolsProvider {
    async fn screen_reader_state(&self, context: &ToolSessionContext) -> TrailResult<ScreenReaderState> {
        self.require_ios_device(context)?;
        read(context, ScreenReaderOperation::STATE, |connection| async move {
            Self::read_screen_reader_state(&IosDeviceVoiceOverActions { connection }).await
        })
        .await
    }

    async fn set_screen_reader_enabled(
        &self,
        enabled: bool,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderState> {
        self.require_ios_device(context)?;
        let change_guard = IosDeviceSessionChangeGuard::new(&context.access);
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::ScreenReader,
            if enabled { ScreenReaderOperation::ENABLE } else { ScreenReaderOperation::DISABLE },
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Change,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                let controller = IosDeviceVoiceOverActions { connection };
                Self::switch_screen_reader(enabled, &controller, &change_guard).await
            },
        )
        .await
    }

    async fn perform_screen_reader_command(
        &self,
        command: ScreenReaderCommand,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.require_ios_device(context)?;
        let operation = ScreenReaderOperation::command(command);
        let sent = input(context, &operation, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let controller = IosDeviceVoiceOverActions { connection: connection.clone() };
            let key_sender = IosDeviceConnectionInput { connection };
            Self::send_screen_reader_command(
                command,
                &controller,
                &key_sender,
                reader,
                IosDeviceScreenReaderTiming::STANDARD,
            )
            .await
        })
        .await?;
        let context = context.clone();
        Ok(ScreenReaderCommandDispatch::new(async move {
            let reading = observe(sent, &context, &operation).await?;
            Ok(Self::screen_reader_payload(reading, !Self::changes_only_the_rotor(command)))
        }))
    }

    async fn move_screen_reader_cursor(
        &self,
        target: &ScreenReaderCursorTarget,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderCommandDispatch> {
        self.require_ios_device(context)?;
        // An element is resolved to its point by the shared rule, from the tree, before any device
        // input.
        let target = match target {
            ScreenReaderCursorTarget::Point(_) => target.clone(),
            ScreenReaderCursorTarget::Element { id } => {
                let tree = self.accessibility_tree(context).await?;
                ScreenReaderCursorTarget::Point(ScreenReaderCursorMatch::activation_point(id, &tree)?)
            }
        };
        let operation = ScreenReaderOperation::CURSOR_MOVE;
        let sent = input(context, operation, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let reads_host_touch = connection.voice_over_reads_host_touch();
            let controller = IosDeviceVoiceOverActions { connection: connection.clone() };
            let touch_sender = Arc::new(IosDeviceConnectionInput { connection });
            Self::send_screen_reader_cursor_move(
                &target,
                &controller,
                touch_sender,
                reads_host_touch,
                reader,
                IosDeviceScreenReaderTiming::STANDARD,
                IosDeviceVoiceOverGestures::pause(),
            )
            .await
        })
        .await?;
        let context = context.clone();
        Ok(ScreenReaderCommandDispatch::new(async move {
            let reading = observe(sent, &context, operation).await?;
            Ok(Self::screen_reader_payload(reading, true))
        }))
    }

    async fn screen_reader_cursor(&self, context: &ToolSessionContext) -> TrailResult<Option<ScreenReaderCursor>> {
        self.require_ios_device(context)?;
        let cursor = read(context, ScreenReaderOperation::CURSOR_READ, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let controller = IosDeviceVoiceOverActions { connection };
            Self::read_screen_reader_cursor(&controller, reader.as_ref()).await
        })
        .await?;
        let Some(cursor) = cursor else { return Ok(None) };
        let tree = self.accessibility_tree(context).await?;
        Ok(Some(Self::cursor_in_tree(cursor, &tree)))
    }

    async fn screen_reader_speech(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ScreenReaderSpeechProviderPayload> {
        self.require_ios_device(context)?;
        read(context, ScreenReaderOperation::SPEECH_READ, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let controller = IosDeviceVoiceOverActions { connection };
            Self::read_screen_reader_speech(since, &controller, reader.as_ref()).await
        })
        .await
    }

    async fn application_announcements(
        &self,
        since: Option<ScreenReaderSpeechMark>,
        context: &ToolSessionContext,
    ) -> TrailResult<ApplicationAnnouncementsProviderPayload> {
        self.require_ios_device(context)?;
        read(context, ScreenReaderOperation::ANNOUNCEMENTS_READ, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let controller = IosDeviceVoiceOverActions { connection };
            Self::read_application_announcements(since, &controller, reader.as_ref()).await
        })
        .await
    }
}

/// The reader's signal (a new phrase or cursor, and the stream's end), so the speech and cursor
/// topics read on a signal, not on a timer. With VoiceOver off there is nothing to follow.
#[async_trait]
impl ScreenReaderSpeechChangeObserving for IosDeviceToolsProvider {
    async fn screen_reader_speech_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.require_ios_device(context)?;
        read(context, ScreenReaderOperation::SPEECH_READ, |connection| async move {
            let reader = IosDeviceVoiceOverSpeech::attached(connection.as_ref());
            let controller = IosDeviceVoiceOverActions { connection };
            Self::speech_change_signals(&controller, reader.as_ref()).await
        })
        .await
    }
}
