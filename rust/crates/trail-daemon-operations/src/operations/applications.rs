//! The applications on a device.

use std::path::{Path, PathBuf};

use trail_api as api;
use trail_application::ApplicationLaunchOptions;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_daemon_runtime::DaemonApplicationOperation;
use trail_wire::header_text;

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listApplications" => list,
    "getApplicationContext" => context,
    "getApplicationIcon" => icon,
    "readApplicationIconAsset" => icon_asset,
    "getApplicationDetails" => details,
    "exportApplication" => export,
    "performNotificationOperation" => notification,
    "performApplicationOperation" => perform,
}

async fn list(call: Call) -> OperationResult {
    let request: api::ApplicationContextRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "application.list")?;
    let result = call.application().list_applications(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::application_list(&result, call.correlation_id(), call.version()))
}

async fn context(call: Call) -> OperationResult {
    let request: api::ApplicationContextRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "application.context")?;
    let result = call.application().application_context(&device_id, &owner).await?;
    OperationReply::json(&trail_wire::application_context(&result, call.correlation_id(), call.version())?)
}

async fn icon(call: Call) -> OperationResult {
    let request: api::ApplicationIconRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "application.icon")?;
    let result = call
        .application()
        .application_icon(&device_id, &request.application_id, request.revision_hint.as_deref(), &owner)
        .await?;
    OperationReply::json(&trail_wire::application_icon(&result, call.correlation_id(), call.version()))
}

async fn icon_asset(call: Call) -> OperationResult {
    let request: api::ApplicationIconAssetRequest = call.body()?;
    // Validates who calls without acquiring a Session.
    call.owner(request.client_kind, &request.client_instance_id, "application.icon.asset")?;
    // The client sends the selector it was given (a name or short reference); it is resolved like
    // the descriptor request did, or the asset of a named device is unreachable.
    let device_id = call.device(&request.device_id).await?;
    let asset = call.application().application_icon_asset(
        &device_id,
        &request.application_id,
        &request.revision,
        &request.sha256,
    )?;
    if !["image/png", "image/jpeg"].contains(&asset.media_type.as_str()) {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The cached application icon has an unsupported content type.",
        )
        .into());
    }
    let headers = vec![
        ("X-Trail-Application-ID", header_text(&asset.application_id)),
        ("X-Trail-Icon-Revision", header_text(&asset.revision)),
        ("X-Trail-Asset-SHA256", header_text(&asset.sha256)),
        ("X-Trail-Asset-Content-Type", header_text(&asset.media_type)),
        ("Content-Length", asset.data.len().to_string()),
    ];
    Ok(OperationReply::bytes(asset.media_type, headers, asset.data))
}

async fn details(call: Call) -> OperationResult {
    let request: api::ApplicationDetailsRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "application.details")?;
    let details = call
        .application()
        .application_details(
            &device_id,
            request.application_id.as_deref(),
            request.include_data_size.unwrap_or(false),
            &owner,
        )
        .await?;
    OperationReply::json(&trail_wire::application_details(&details, call.correlation_id(), call.version()))
}

async fn export(call: Call) -> OperationResult {
    let request: api::ApplicationExportRequest = call.body()?;
    let destination = Path::new(&request.destination);
    if !destination.is_absolute() {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "The export destination must be an absolute path.",
        )
        .detail("field", "destination")
        .into());
    }
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "application.export")?;
    let export = call
        .application()
        .export_application(&device_id, request.application_id.as_deref(), destination, &owner)
        .await?;
    OperationReply::json(&api::ApplicationExportResponse {
        application_id: export.application_id,
        files: export.files,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn notification(call: Call) -> OperationResult {
    use trail_application::{NotificationOperation, PushMessage};

    let request: api::NotificationOperationRequest = call.body()?;
    let operation = match request.operation {
        api::NotificationOperation::SendPush => NotificationOperation::SendPush(PushMessage {
            application_id: request
                .application_id
                .clone()
                .ok_or_else(|| missing("Name the app to test.", "applicationId"))?,
            title: request.title,
            body: request.body,
            data: request.data.unwrap_or_default(),
        }),
        api::NotificationOperation::OpenNotifications => {
            if request.application_id.is_some()
                || request.title.is_some()
                || request.body.is_some()
                || request.data.is_some()
            {
                return Err(missing("Opening the notification shade takes only a device.", "operation").into());
            }
            NotificationOperation::OpenNotifications
        }
    };
    let device_id = call.device(&request.device_id).await?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, request.operation.as_str())?;
    let notifications_allowed = call.application().perform_notification(&device_id, operation, &owner).await?;
    OperationReply::json(&api::NotificationOperationResponse {
        operation: request.operation,
        device_id: device_id.as_str().to_owned(),
        application_id: request.application_id,
        notifications_allowed,
        metadata: trail_wire::metadata(call.correlation_id(), call.version()),
    })
}

async fn perform(call: Call) -> OperationResult {
    let request: api::ApplicationOperationRequest = call.body()?;
    let operation = application_operation(&request)?;
    let device_id = call.device(&request.device_id).await?;
    let name = format!("application.{}", request.operation.as_str());
    let owner = call.owner(request.client_kind, &request.client_instance_id, name)?;
    let receipt = call.application().perform_application_operation(&device_id, &operation, &owner).await?;
    OperationReply::json(&trail_wire::application_operation(&receipt, call.correlation_id(), call.version())?)
}

fn missing(message: &str, field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("field", field)
}

fn application_operation(request: &api::ApplicationOperationRequest) -> TrailResult<DaemonApplicationOperation> {
    use DaemonApplicationOperation as Operation;
    use api::ApplicationOperation as Wire;

    let selected = || request.application_id.clone();
    let named =
        || selected().ok_or_else(|| missing("This application operation requires applicationId.", "applicationId"));
    Ok(match request.operation {
        Wire::Select => Operation::Select(named()?),
        Wire::Install => {
            let path = request
                .bundle_path
                .as_ref()
                .ok_or_else(|| missing("Application install requires bundlePath.", "bundlePath"))?;
            Operation::Install(PathBuf::from(path))
        }
        Wire::Uninstall => Operation::Uninstall(named()?),
        Wire::Launch => Operation::Launch(
            selected(),
            ApplicationLaunchOptions {
                relaunch: request.relaunch.unwrap_or(false),
                arguments: request.arguments.clone().unwrap_or_default(),
            },
        ),
        Wire::Activate => Operation::Activate(selected()),
        Wire::Terminate => Operation::Terminate(selected()),
        Wire::Reset => Operation::Reset(selected()),
        Wire::ClearData => Operation::ClearData(selected()),
        Wire::OpenUrl => {
            let url = request
                .url
                .as_deref()
                .and_then(trail_application::url_string_with_scheme)
                .ok_or_else(|| missing("Application openURL requires an absolute URL with a scheme.", "url"))?;
            Operation::OpenUrl(url)
        }
    })
}
