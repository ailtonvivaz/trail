//! Which applications' data a plan erases, and the confirmation that asks for on a physical
//! device.

use std::collections::BTreeSet;

use trail_base::{DeviceEnvironment, TrailResult};
use trail_device::DeviceDescriptor;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, ConfirmationScope, SessionCallConfirmation};

use super::action_plan::{ActionPlan, ActionPlanApplicationOperation, ActionPlanStepCall};

impl ActionPlanApplicationOperation {
    /// The application whose data this operation erases, when it erases data. `Some(None)` = the
    /// selected application.
    fn erases_data(&self) -> Option<Option<&str>> {
        match self {
            Self::Uninstall(application) => Some(Some(application)),
            Self::Reset(application) | Self::ClearData(application) => Some(application.as_deref()),
            _ => None,
        }
    }
}

impl ActionPlan {
    /// Stands for the selected application when a step names none and the caller knows no app.
    pub const SELECTED_APPLICATION: &'static str = "the selected application";

    /// The applications whose data a step erases, sorted. A step without an application erases
    /// `selected_application`'s data, or `SELECTED_APPLICATION`'s when the caller knows none.
    pub fn erased_applications(&self, selected_application: Option<&str>) -> Vec<String> {
        let mut applications = BTreeSet::new();
        for step in &self.steps {
            let ActionPlanStepCall::Application(operation) = &step.call else { continue };
            let Some(application) = operation.erases_data() else { continue };
            applications.insert(application.or(selected_application).unwrap_or(Self::SELECTED_APPLICATION).to_owned());
        }
        applications.into_iter().collect()
    }

    /// Erasing app data runs without a question on a simulator or an emulator, where nothing is the
    /// person's own. On a physical device the person's data is real: the plan asks for this call's
    /// confirmation before its first step, so a Run never stops halfway on its own erase step.
    pub fn require_erasure_confirmation(
        &self,
        device: &DeviceDescriptor,
        subject: &str,
        selected_application: Option<&str>,
    ) -> TrailResult<()> {
        if device.environment != DeviceEnvironment::Physical || SessionCallConfirmation::is_confirmed() {
            return Ok(());
        }
        let applications = self.erased_applications(selected_application);
        if applications.is_empty() {
            return Ok(());
        }
        let mut request = ConfirmationRequest::new(
            ConfirmableEffect::APPLICATION_RESET,
            format!(
                "This {subject} erases app data for {} on the physical device {}.",
                applications.join(", "),
                device.name
            ),
        );
        request.scope = ConfirmationScope::EveryCall;
        Err(request.required_error().detail("deviceId", device.device_id.as_str()))
    }
}
