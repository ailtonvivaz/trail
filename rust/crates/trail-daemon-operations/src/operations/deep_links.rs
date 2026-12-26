//! The Deep Links saved for an application.

use trail_api as api;
use trail_base::{TrailError, TrailErrorCode};

use super::operations;
use crate::call::Call;
use crate::{OperationReply, OperationResult};

operations! {
    "listSavedDeepLinks" => list,
    "saveDeepLink" => save,
    "deleteSavedDeepLink" => delete,
}

async fn list(call: Call) -> OperationResult {
    let request: api::SavedDeepLinkApplicationRequest = call.body()?;
    let collection = call.application().saved_deep_links(&request.application_id)?;
    OperationReply::json(&trail_wire::saved_deep_links(&collection, call.correlation_id(), call.version()))
}

async fn save(call: Call) -> OperationResult {
    let request: api::SavedDeepLinkSaveRequest = call.body()?;
    let url = trail_application::url_string_with_scheme(&request.url).ok_or_else(|| {
        TrailError::new(TrailErrorCode::InvalidArgument, "A saved Deep Link requires an absolute URL.")
            .detail("field", "url")
    })?;
    let collection = call.application().save_deep_link(&request.application_id, Some(&request.name), &url)?;
    OperationReply::json(&trail_wire::saved_deep_links(&collection, call.correlation_id(), call.version()))
}

async fn delete(call: Call) -> OperationResult {
    let request: api::SavedDeepLinkDeleteRequest = call.body()?;
    let deleted = call.application().delete_saved_deep_link(&request.application_id, &request.link_id)?;
    OperationReply::json(&trail_wire::saved_deep_link_deletion(
        &request.application_id,
        &request.link_id,
        deleted,
        call.correlation_id(),
        call.version(),
    ))
}
