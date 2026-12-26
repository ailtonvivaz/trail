//! An app's files, preferences and databases.

use trail_api as api;
use trail_diagnostics::{AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listAppDataSources" => sources,
    "readAppDataContent" => content,
    "readAppDataTable" => table,
}

async fn sources(call: Call) -> OperationResult {
    let request: api::AppDataSourcesRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let sources = AppDataListSourcesRequest::new(request.application_id.as_str())?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.appData.listSources")?;
    let result = call.application().list_app_data_sources(&device_id, &sources, &owner).await?;
    OperationReply::json(&trail_wire::app_data_sources(&result, call.correlation_id(), call.version())?)
}

async fn content(call: Call) -> OperationResult {
    let request: api::AppDataContentRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let content = AppDataReadContentRequest::new(request.application_id.as_str(), request.source_id.as_str())?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.appData.readContent")?;
    let result = call.application().read_app_data_content(&device_id, &content, &owner).await?;
    OperationReply::json(&trail_wire::app_data_content(&result, call.correlation_id(), call.version())?)
}

async fn table(call: Call) -> OperationResult {
    let request: api::AppDataTableRequest = call.body()?;
    let device_id = call.device(&request.device_id).await?;
    let table = AppDataReadTableRequest::new(
        request.application_id.as_str(),
        request.source_id.as_str(),
        request.table.as_str(),
        request.offset,
        request.limit,
        request.include_internal,
    )?;
    let owner = call.owner(request.client_kind, &request.client_instance_id, "tools.appData.readTable")?;
    let result = call.application().read_app_data_table(&device_id, &table, &owner).await?;
    OperationReply::json(&trail_wire::app_data_table_page(&result, call.correlation_id(), call.version())?)
}
