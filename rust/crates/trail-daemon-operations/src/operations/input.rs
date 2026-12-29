//! Input on a device.

use trail_api as api;
use trail_wire::AgentScreenReferences;

use super::operations;
use super::perception::record_agent_screen;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "scrollUntil" => scroll,
    "captureFullPageScreenshot" => full_page,
    "performInputAction" => perform,
}

async fn full_page(call: Call) -> OperationResult {
    let request: api::FullPageScreenshotRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let owner = call.reader_owner(&reader, "screen.full-page")?;
    let scroll = AgentScreenReferences::with_reader_sync(Some(reader), || trail_wire::full_page_request(&request))?;
    let capture = call.application().full_page_screenshot(device_id, owner, scroll).await?;
    let mut headers = vec![
        ("X-Trail-Correlation-ID", trail_wire::header_text(call.correlation_id())),
        ("X-Trail-Page-Count", capture.pages.to_string()),
        ("X-Trail-Page-Stop", capture.stop.to_owned()),
        ("X-Trail-Viewport-Height", capture.viewport.height.to_string()),
    ];
    if let Some(top) = capture.viewport.fixed_top_height {
        headers.push(("X-Trail-Fixed-Top-Height", top.to_string()));
    }
    if let Some(bottom) = capture.viewport.fixed_bottom_height {
        headers.push(("X-Trail-Fixed-Bottom-Height", bottom.to_string()));
    }
    Ok(OperationReply::bytes("image/png", headers, capture.png))
}

async fn scroll(call: Call) -> OperationResult {
    let request: api::ScrollRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let owner = call.reader_owner(&reader, "scroll")?;
    // `until` is the element wait's condition, so it may name an `@eN` of the last screen read.
    let scroll =
        AgentScreenReferences::with_reader_sync(Some(reader.clone()), || trail_wire::scroll_request(&request))?;
    let result = call.application().scroll(&device_id, &owner, scroll).await?;
    let projection = request.perception_projection.unwrap_or(api::PerceptionProjection::Canonical);
    if projection == api::PerceptionProjection::Agent {
        record_agent_screen(result.terminal_snapshot.as_deref(), &reader);
    }
    OperationReply::json(&trail_wire::scroll_response(
        &result,
        &device_id,
        call.correlation_id(),
        call.version(),
        projection,
    )?)
}

async fn perform(call: Call) -> OperationResult {
    let request: api::InputActionRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let reader = call.reader(&device_id, request.client_kind, &request.client_instance_id)?;
    let action =
        AgentScreenReferences::with_reader_sync(Some(reader.clone()), || trail_wire::input_action_request(&request))?;
    let owner = call.reader_owner(&reader, format!("input.{}", action.action.summary().kind.as_str()))?;
    let receipt = call.application().perform_input(&device_id, &owner, action).await?;
    let projection = request.perception_projection.unwrap_or(api::PerceptionProjection::Canonical);
    if projection == api::PerceptionProjection::Agent {
        let settled = receipt.synchronization.as_ref().and_then(|result| result.snapshot_after_settling());
        record_agent_screen(settled, &reader);
    }
    OperationReply::json(&trail_wire::input_action_response(
        &receipt,
        call.correlation_id(),
        call.version(),
        projection,
    )?)
}
