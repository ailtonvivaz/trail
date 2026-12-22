use crate::app_data::{
    AppDataContent, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest,
    AppDataSourceListPayload, AppDataTablePage,
};
use crate::context::DiagnosticsContext;
use async_trait::async_trait;
use trail_base::TrailResult;

#[async_trait]
pub trait AppDataToolProvider<C: DiagnosticsContext>: Send + Sync {
    async fn list_app_data_sources(
        &self,
        request: &AppDataListSourcesRequest,
        context: &C,
    ) -> TrailResult<AppDataSourceListPayload>;

    async fn read_app_data_content(
        &self,
        request: &AppDataReadContentRequest,
        context: &C,
    ) -> TrailResult<AppDataContent>;

    async fn read_app_data_table(
        &self,
        request: &AppDataReadTableRequest,
        context: &C,
    ) -> TrailResult<AppDataTablePage>;
}
