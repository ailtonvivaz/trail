//! The pasteboard of an iOS Simulator.

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    IosSimulatorGuestService, IosSimulatorGuestServiceAvailability, IosSimulatorGuestServices, SimulatorCommand,
    SimulatorCommandResult,
};
use trail_logging::{Area, LogValue, Logger};
use trail_tools::{ClipboardContract, ClipboardToolProvider, ToolSessionContext};

use crate::provider::IosSimulatorToolsProvider;

static LOG: Logger = Logger::new(Area::Ios, "clipboard");

const NAMESPACE_MESSAGE: &str = "The iOS Simulator clipboard provider cannot serve this device namespace.";

/// How the clipboard reaches the guest.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorClipboardRoute {
    /// `devicectl device pasteboard`, which talks to the guest's `dtpasteboardd`.
    Devicectl,
    /// `simctl pbcopy`/`pbpaste`, which predates CoreDevice and needs no guest service.
    Simctl,
}

/// `devicectl device pasteboard` speaks to `dtpasteboardd` in the guest, and that service is part
/// of the `dt*` family only Xcode 27's CoreSimulator installs. Xcode 26's `devicectl` does list
/// simulators, so the binary being there proves nothing — the guest service is the fact. Without
/// it, the pre-CoreDevice `simctl` route carries the clipboard.
pub(crate) fn clipboard_route(services: &IosSimulatorGuestServices) -> IosSimulatorClipboardRoute {
    let route = if services.availability(IosSimulatorGuestService::Pasteboard)
        == IosSimulatorGuestServiceAvailability::Available
    {
        IosSimulatorClipboardRoute::Devicectl
    } else {
        IosSimulatorClipboardRoute::Simctl
    };
    LOG.notice("Clipboard route", &[("route", LogValue::private(format_args!("{route:?}")))]);
    route
}

#[async_trait]
impl ClipboardToolProvider for IosSimulatorToolsProvider {
    async fn read_clipboard(&self, context: &ToolSessionContext) -> TrailResult<String> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        let udid = context.device_id().native_identifier();
        let command = match clipboard_route(&self.guest_services) {
            IosSimulatorClipboardRoute::Devicectl => {
                self.xcrun(["devicectl", "device", "pasteboard", "paste", "--quiet", "--device", udid])
            }
            IosSimulatorClipboardRoute::Simctl => self.xcrun(["simctl", "pbpaste", udid]),
        };
        let result = self
            .run_clipboard_command(
                command.output_limit_bytes(ClipboardContract::MAXIMUM_UTF8_BYTES + 1),
                "read",
                context,
            )
            .await?;
        ClipboardContract::validate(&result.standard_output)?;
        Ok(result.standard_output)
    }

    async fn write_clipboard(&self, text: &str, context: &ToolSessionContext) -> TrailResult<()> {
        self.require_context(context, NAMESPACE_MESSAGE)?;
        ClipboardContract::validate(text)?;
        let udid = context.device_id().native_identifier();
        let command = match clipboard_route(&self.guest_services) {
            IosSimulatorClipboardRoute::Devicectl => {
                self.xcrun(["devicectl", "device", "pasteboard", "copy", "--quiet", "--device", udid])
            }
            IosSimulatorClipboardRoute::Simctl => self.xcrun(["simctl", "pbcopy", udid]),
        };
        self.run_clipboard_command(command.standard_input(text.as_bytes()), "write", context).await.map(drop)
    }
}

impl IosSimulatorToolsProvider {
    async fn run_clipboard_command(
        &self,
        command: SimulatorCommand,
        operation: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<SimulatorCommandResult> {
        let result = match self.command_executor.run(command, self.mutation_timeout()).await {
            Ok(result) => result,
            Err(error) => {
                LOG.debug(
                    "A clipboard command failed",
                    &[
                        ("operation", LogValue::private(operation)),
                        ("deviceId", LogValue::public(context.device_id().clone())),
                        ("cause", LogValue::error(&error)),
                    ],
                );
                return Err(error);
            }
        };
        if !result.termination.succeeded() {
            LOG.debug(
                "A clipboard command returned a native failure",
                &[
                    ("operation", LogValue::private(operation)),
                    ("deviceId", LogValue::public(context.device_id().clone())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The iOS Simulator clipboard operation failed.",
            )
            .retryable(true));
        }
        Ok(result)
    }
}
