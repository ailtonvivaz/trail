use crate::permissions::{
    AppPermissionsProviderPayload, AppPermissionsResult, PermissionContract, PermissionKind, PermissionMutationResult,
    PermissionStatus,
};
use crate::toolbox::{ToolProvider, ToolSessionContext, TrailToolbox, ordered};
use async_trait::async_trait;
use std::collections::HashSet;
use std::sync::Arc;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_session::DeviceSessionAccess;

#[async_trait]
pub trait PermissionsToolProvider: ToolProvider {
    async fn list_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload>;

    async fn set_permission(
        &self,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload>;

    async fn reset_permissions(
        &self,
        bundle_id: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload>;
}

impl TrailToolbox {
    pub async fn list_permissions(
        &self,
        bundle_id: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AppPermissionsResult> {
        PermissionContract::validate(bundle_id)?;
        let context = ToolSessionContext::new(access);
        let payload = self.permissions_provider(&context)?.list_permissions(bundle_id, &context).await?;
        permissions_result(payload, bundle_id, &context)
    }

    pub async fn set_permission(
        &self,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        access: &DeviceSessionAccess,
    ) -> TrailResult<PermissionMutationResult> {
        PermissionContract::validate(bundle_id)?;
        let context = ToolSessionContext::new(access);
        let provider = self.permissions_provider(&context)?;
        let (application, session) = (bundle_id.to_owned(), context.clone());
        let payload = ordered(access, "tools.permissions.set", move || async move {
            provider.set_permission(&application, kind, status, &session).await
        })
        .await?
        .ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "Permission mutation returned no confirmation.")
        })?;
        let permissions = permissions_result(payload, bundle_id, &context)?;
        if !permissions.permissions.iter().any(|permission| permission.kind == kind && permission.status == status) {
            return Err(TrailError::new(
                TrailErrorCode::ActionOutcomeUnknown,
                "The requested permission state could not be confirmed.",
            )
            .detail("bundleId", bundle_id)
            .detail("kind", kind.as_str())
            .detail("requestedStatus", status.as_str()));
        }
        Ok(PermissionMutationResult { permissions, kind: Some(kind), requested_status: Some(status) })
    }

    pub async fn reset_permissions(
        &self,
        bundle_id: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<PermissionMutationResult> {
        PermissionContract::validate(bundle_id)?;
        let context = ToolSessionContext::new(access);
        let provider = self.permissions_provider(&context)?;
        let (application, session) = (bundle_id.to_owned(), context.clone());
        let payload = ordered(access, "tools.permissions.reset", move || async move {
            provider.reset_permissions(&application, &session).await
        })
        .await?
        .ok_or_else(|| TrailError::new(TrailErrorCode::Internal, "Permission reset returned no confirmation."))?;
        Ok(PermissionMutationResult {
            permissions: permissions_result(payload, bundle_id, &context)?,
            kind: None,
            requested_status: None,
        })
    }

    fn permissions_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn PermissionsToolProvider>> {
        let (_, provider) = self.tool::<dyn PermissionsToolProvider>(context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not implement application permissions.",
            )
            .detail("providerId", base.provider_id())
            .detail("capability", "permissions")
        })?;
        Ok(provider)
    }
}

fn permissions_result(
    payload: AppPermissionsProviderPayload,
    expected_bundle_id: &str,
    context: &ToolSessionContext,
) -> TrailResult<AppPermissionsResult> {
    if payload.bundle_id != expected_bundle_id {
        return Err(TrailError::new(
            TrailErrorCode::Internal,
            "Permission provider returned a different application identity.",
        ));
    }
    let mut canonical_kinds = HashSet::new();
    let mut native_identifiers = HashSet::new();
    for permission in &payload.permissions {
        let unknown = permission.kind == PermissionKind::Unknown;
        let settable: HashSet<_> = permission.settable_statuses.iter().collect();
        let coherent = (unknown || canonical_kinds.insert(permission.kind))
            && settable.len() == permission.settable_statuses.len()
            && permission.impacts.keys().all(|status| settable.contains(status))
            && permission.native_identifiers.iter().all(|identifier| native_identifiers.insert(identifier))
            && (!unknown
                || (permission.native_identifiers.len() == 1
                    && permission.settable_statuses.is_empty()
                    && permission.impacts.is_empty()));
        if !coherent {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "Permission provider returned an invalid permission catalog.",
            ));
        }
    }
    Ok(AppPermissionsResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        bundle_id: payload.bundle_id,
        permissions: payload.permissions,
        note: payload.note,
    })
}
