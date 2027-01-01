use super::*;
use trail_device::{
    DeviceFoldChangeObserving, DeviceFoldChangeRequest, DeviceFoldConnection, DeviceFoldDrive, DeviceFoldState,
};

#[async_trait]
impl DeviceFoldConnection for Connection {
    async fn fold_state(&self) -> TrailResult<DeviceFoldState> {
        self.require_feature(crate::Feature::Fold)?;
        self.control.fold_state().await
    }

    async fn change_fold(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        self.require_feature(crate::Feature::Fold)?;
        let before = self.control.geometry().await?;
        let changed = self.control.change_fold(request).await;
        // A cancelled sweep or a lost reply may also have left the hinge on the other panel.
        self.events.fold.notify_all();
        self.events.screen.notify_all();
        let state = changed?;
        if self.screen_geometry().await? != before {
            self.video.refresh_configuration().await;
        }
        Ok(state)
    }

    async fn drive_fold(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        self.require_feature(crate::Feature::Fold)?;
        let result = self.control.drive_fold(drive.validated()?).await;
        self.events.fold.notify_all();
        self.events.screen.notify_all();
        result
    }
}

#[async_trait]
impl DeviceFoldChangeObserving for Connection {
    async fn fold_changes(&self) -> TrailResult<EventStream<()>> {
        self.require_feature(crate::Feature::Fold)?;
        Ok(self.events.fold.changes(None))
    }
}
