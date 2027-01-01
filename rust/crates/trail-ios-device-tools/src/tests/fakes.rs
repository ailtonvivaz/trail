//! A scripted device for the state tools' tests: location, clipboard, settings and the generic
//! actions.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use serde_json::Value;
use trail_base::{Capabilities, CapabilityRequest, TrailResult};
use trail_device::DeviceRestoreKey;
use trail_ios_device_contracts::*;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest};

use crate::IosDeviceChangeGuarding;

fn locked<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Default)]
pub(super) struct FakeChannel {
    closes: Mutex<usize>,
}

impl FakeChannel {
    pub fn close_count(&self) -> usize {
        *locked(&self.closes)
    }
}

#[async_trait]
impl IosDeviceChannel for FakeChannel {
    async fn close(&self) -> Result<(), IosDeviceServiceFailure> {
        *locked(&self.closes) += 1;
        Ok(())
    }
}

#[derive(Clone)]
pub(super) struct Script {
    pub archive: Option<Arc<dyn IosHttpArchiveService>>,
    pub app: Option<IosDeviceAppDetails>,
    pub processes: Vec<IosDeviceProcess>,
    pub offered_services: Vec<String>,
    pub clipboard: IosDeviceClipboardSnapshot,
    pub settings: IosDeviceConfigurationSnapshot,
    /// Returned by every call when set.
    pub failure: Option<IosDeviceServiceFailure>,
    /// Returned by the touch and key sends when set.
    pub input_failure: Option<IosDeviceInputFailure>,
    /// The two settings only the generic actions carry (`None`: the getter fails).
    pub increase_contrast: Option<bool>,
    pub voice_over: Option<bool>,
    /// Whether VoiceOver reads host touches (false on iOS 26).
    pub voice_over_reads_host_touch: bool,
}

impl Default for Script {
    fn default() -> Self {
        use IosDeviceConfigurationSetting as Setting;
        let values = [
            (Setting::Appearance, "\"light\""),
            (Setting::TextSize, "\"large\""),
            (Setting::ReduceMotion, "false"),
            (Setting::ReduceTransparency, "false"),
            (Setting::ShowBorders, "false"),
            (Setting::ColorFilter, r#"{"enabled":false,"filterType":null,"intensity":null}"#),
        ];
        Self {
            archive: None,
            app: None,
            processes: Vec::new(),
            offered_services: all_services(),
            clipboard: IosDeviceClipboardSnapshot {
                change_count: Some(1),
                item_count: 1,
                types: vec!["public.utf8-plain-text".to_owned()],
                text: Some("before".to_owned()),
                ..IosDeviceClipboardSnapshot::default()
            },
            settings: IosDeviceConfigurationSnapshot {
                values: values.into_iter().map(|(setting, value)| (setting, value.to_owned())).collect(),
                unreadable: HashMap::new(),
            },
            failure: None,
            input_failure: None,
            increase_contrast: Some(false),
            voice_over: Some(false),
            voice_over_reads_host_touch: true,
        }
    }
}

pub(super) fn all_services() -> Vec<String> {
    [IosDeviceServiceName::INSTRUMENTS, IosDeviceServiceName::PASTEBOARD, IosDeviceServiceName::CONFIGURATION]
        .map(str::to_owned)
        .to_vec()
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum Call {
    Simulate(f64, f64),
    Clear,
    ReadClipboard,
    WriteClipboard(String),
    ReadSettings,
    ApplySetting(IosDeviceConfigurationSetting, String),
    OpenClipboardChanges,
}

#[derive(Default)]
struct State {
    script: Script,
    calls: Vec<Call>,
    channels: Vec<Arc<FakeChannel>>,
    invocations: Vec<String>,
    clipboard_handler: Option<IosDeviceChannelEventHandler>,
    exit_handler: Option<IosDeviceChannelEventHandler>,
}

#[derive(Clone, Default)]
pub(super) struct FakeIosDeviceState {
    state: Arc<Mutex<State>>,
    attachments: Arc<IosDeviceGenerationAttachments>,
}

impl FakeIosDeviceState {
    pub fn new(script: Script) -> Self {
        let fake = Self::default();
        fake.state().script = script;
        fake
    }

    fn state(&self) -> MutexGuard<'_, State> {
        locked(&self.state)
    }

    pub fn calls(&self) -> Vec<Call> {
        self.state().calls.clone()
    }

    pub fn channels(&self) -> Vec<Arc<FakeChannel>> {
        self.state().channels.clone()
    }

    /// The generic actions asked of the device, in order (the full action identifiers).
    pub fn invocations(&self) -> Vec<String> {
        self.state().invocations.clone()
    }

    pub fn set_failure(&self, failure: Option<IosDeviceServiceFailure>) {
        self.state().script.failure = failure;
    }

    /// The user changing a setting on the iPhone itself: lands without being a call Trail made.
    pub fn change_setting_on_device(&self, setting: IosDeviceConfigurationSetting, value_json: &str) {
        self.state().script.settings.values.insert(setting, value_json.to_owned());
    }

    pub fn push_clipboard_change(&self) {
        let handler = self.state().clipboard_handler.clone();
        if let Some(handler) = handler {
            handler(IosDeviceChannelEvent::Element(b"{}".to_vec()));
        }
    }

    pub fn set_processes(&self, processes: Vec<IosDeviceProcess>) {
        self.state().script.processes = processes;
    }

    /// The process the last termination monitor watches ends.
    pub fn end_process(&self) {
        let handler = self.state().exit_handler.clone().expect("no process is watched");
        handler(IosDeviceChannelEvent::Element(b"{}".to_vec()));
    }

    fn record(&self, call: Call) -> Result<(), IosDeviceServiceFailure> {
        let mut state = self.state();
        state.calls.push(call);
        state.script.failure.clone().map_or(Ok(()), Err)
    }

    fn invoke_action(&self, action: &str, input: &[u8]) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        let name = action.strip_prefix(IosDeviceConfigurationActions::ACTION_PREFIX).unwrap_or(action);
        let (key, is_set) = match name {
            "getdeviceincreasecontrast" => ("increaseContrast", false),
            "setdeviceincreasecontrast" => ("increaseContrast", true),
            "getvoiceover" => ("voiceOverConfiguration", false),
            "setvoiceover" => ("voiceOverConfiguration", true),
            _ => return Err(IosDeviceServiceFailure::Refused("unknown action".into())),
        };
        let is_contrast = key == "increaseContrast";
        let mut state = self.state();
        state.invocations.push(action.to_owned());
        if let Some(failure) = &state.script.failure {
            return Err(failure.clone());
        }
        if is_set {
            let enabled = IosDeviceConfigurationActions::decode_enabled(input, key)?;
            if is_contrast {
                state.script.increase_contrast = Some(enabled);
            } else {
                state.script.voice_over = Some(enabled);
            }
            return Ok(Vec::new());
        }
        let current = if is_contrast { state.script.increase_contrast } else { state.script.voice_over };
        let Some(current) = current else { return Err(IosDeviceServiceFailure::Refused("getter refused".into())) };
        let mut inner = plist::Dictionary::new();
        inner.insert("enabled".into(), plist::Value::Boolean(current));
        let mut root = plist::Dictionary::new();
        root.insert(key.into(), plist::Value::Dictionary(inner));
        IosDeviceConfigurationActions::encode(root)
    }
}

#[async_trait]
impl IosDeviceStateToolsConnection for FakeIosDeviceState {
    fn device_services(&self) -> Result<Arc<dyn IosDeviceServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(FakeGenericServices(self.clone())))
    }

    fn location_services(&self) -> Result<Arc<dyn IosDeviceLocationServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn clipboard_services(&self) -> Result<Arc<dyn IosDeviceClipboardServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn configuration_services(&self) -> Result<Arc<dyn IosDeviceConfigurationServices>, IosDeviceServiceFailure> {
        Ok(Arc::new(self.clone()))
    }

    fn performance_services(&self) -> Result<Arc<dyn IosDevicePerformanceServices>, IosDeviceServiceFailure> {
        Err(IosDeviceServiceFailure::Unsupported("This fake samples nothing.".into()))
    }

    async fn send_touch_contacts(
        &self,
        _contacts: &[IosDeviceTouchContact],
    ) -> Result<(), IosDeviceConnectionInputFailure> {
        match self.state().script.input_failure.clone() {
            Some(failure) => Err(failure.into()),
            None => Ok(()),
        }
    }

    async fn send_key_chord(&self, _usages: &[u16]) -> Result<(), IosDeviceConnectionInputFailure> {
        match self.state().script.input_failure.clone() {
            Some(failure) => Err(failure.into()),
            None => Ok(()),
        }
    }

    fn voice_over_reads_host_touch(&self) -> bool {
        self.state().script.voice_over_reads_host_touch
    }

    fn offered_services(&self) -> Vec<String> {
        self.state().script.offered_services.clone()
    }

    fn attachments(&self) -> Arc<IosDeviceGenerationAttachments> {
        self.attachments.clone()
    }
}

#[async_trait]
impl IosDeviceLocationServices for FakeIosDeviceState {
    async fn simulate_location(&self, latitude: f64, longitude: f64) -> Result<(), IosDeviceServiceFailure> {
        self.record(Call::Simulate(latitude, longitude))
    }

    async fn clear_simulated_location(&self) -> Result<(), IosDeviceServiceFailure> {
        self.record(Call::Clear)
    }
}

#[async_trait]
impl IosDeviceClipboardServices for FakeIosDeviceState {
    async fn read_clipboard(&self) -> Result<IosDeviceClipboardSnapshot, IosDeviceServiceFailure> {
        self.record(Call::ReadClipboard)?;
        Ok(self.state().script.clipboard.clone())
    }

    async fn write_clipboard_text(&self, text: &str) -> Result<(), IosDeviceServiceFailure> {
        self.record(Call::WriteClipboard(text.to_owned()))?;
        let mut state = self.state();
        let change_count = state.script.clipboard.change_count.unwrap_or(0) + 1;
        state.script.clipboard = IosDeviceClipboardSnapshot {
            change_count: Some(change_count),
            item_count: 1,
            types: vec!["public.utf8-plain-text".to_owned()],
            text: Some(text.to_owned()),
            ..IosDeviceClipboardSnapshot::default()
        };
        Ok(())
    }

    async fn open_clipboard_changes(
        &self,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        self.record(Call::OpenClipboardChanges)?;
        let channel = Arc::new(FakeChannel::default());
        let mut state = self.state();
        state.channels.push(channel.clone());
        state.clipboard_handler = Some(events);
        Ok(channel)
    }
}

#[async_trait]
impl IosDeviceConfigurationServices for FakeIosDeviceState {
    async fn read_settings(&self) -> Result<IosDeviceConfigurationSnapshot, IosDeviceServiceFailure> {
        self.record(Call::ReadSettings)?;
        Ok(self.state().script.settings.clone())
    }

    async fn apply_setting(
        &self,
        setting: IosDeviceConfigurationSetting,
        value_json: &str,
    ) -> Result<(), IosDeviceServiceFailure> {
        self.record(Call::ApplySetting(setting, value_json.to_owned()))?;
        if setting == IosDeviceConfigurationSetting::IncreaseContrast {
            // Not in the typed read (no getter there): the generic getter shows it.
            self.state().script.increase_contrast = Some(value_json == "true");
            return Ok(());
        }
        self.change_setting_on_device(setting, value_json);
        Ok(())
    }
}

/// The device services of the fake: only the generic actions answer.
struct FakeGenericServices(FakeIosDeviceState);

fn unused<T>() -> Result<T, IosDeviceServiceFailure> {
    Err(IosDeviceServiceFailure::Unsupported("This fake does not do that.".into()))
}

impl Capabilities for FakeGenericServices {
    fn offer_capabilities(self: Arc<Self>, request: &mut CapabilityRequest) {
        if let Some(service) = self.0.state().script.archive.clone() {
            request.offer::<dyn IosHttpArchiveService>(|| service);
        }
        request.offer::<dyn IosCoreDeviceInvoking>(|| self.clone());
    }
}

#[async_trait]
impl IosDeviceServices for FakeGenericServices {
    async fn installed_apps(&self, _: bool) -> Result<Vec<IosDeviceInstalledApp>, IosDeviceServiceFailure> {
        Ok(Vec::new())
    }

    async fn launch_app(
        &self,
        _: &str,
        _: &[String],
        _: &HashMap<String, String>,
        _: bool,
    ) -> Result<IosDeviceLaunchedProcess, IosDeviceServiceFailure> {
        unused()
    }

    async fn running_processes(&self) -> Result<Vec<IosDeviceProcess>, IosDeviceServiceFailure> {
        Ok(self.0.state().script.processes.clone())
    }

    async fn signal_process(
        &self,
        _: u32,
        _: IosDeviceSignal,
    ) -> Result<IosDeviceSignalDelivery, IosDeviceServiceFailure> {
        unused()
    }

    async fn uninstall_app(&self, _: &str) -> Result<(), IosDeviceServiceFailure> {
        unused()
    }

    async fn install_app(&self, _: &Path) -> Result<(), IosDeviceServiceFailure> {
        unused()
    }

    async fn app_details(&self, _: &str) -> Result<IosDeviceAppDetails, IosDeviceServiceFailure> {
        // As the device answers for an app it does not have.
        self.0.state().script.app.clone().ok_or_else(|| IosDeviceServiceFailure::Refused("no such app".into()))
    }

    async fn app_icon(&self, _: &str, _: i64) -> Result<IosDeviceAppIcon, IosDeviceServiceFailure> {
        unused()
    }

    async fn list_files(&self, _: &IosDeviceFileDomain, _: &str) -> Result<Vec<String>, IosDeviceServiceFailure> {
        unused()
    }

    async fn pull_file(&self, _: &IosDeviceFileDomain, _: &str, _: &Path) -> Result<i64, IosDeviceServiceFailure> {
        unused()
    }

    async fn open_termination_monitor(
        &self,
        _: u32,
        events: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        let channel = Arc::new(FakeChannel::default());
        let mut state = self.0.state();
        state.channels.push(channel.clone());
        state.exit_handler = Some(events);
        Ok(channel)
    }
}

#[async_trait]
impl IosCoreDeviceInvoking for FakeGenericServices {
    async fn invoke(
        &self,
        _service: &str,
        _feature: Option<&str>,
        action: Option<&str>,
        input: &[u8],
    ) -> Result<Vec<u8>, IosDeviceServiceFailure> {
        self.0.invoke_action(action.unwrap_or_default(), input)
    }

    async fn open_channel(
        &self,
        _: &str,
        _: &str,
        _: &[u8],
        _: IosDeviceChannelEventHandler,
    ) -> Result<Arc<dyn IosDeviceChannel>, IosDeviceServiceFailure> {
        unused()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub(super) enum GuardEvent {
    Confirm(ConfirmableEffect),
    Record(DeviceRestoreKey, Value),
    Forget(DeviceRestoreKey),
}

/// Records what the providers ask of the change guard, in order.
pub(super) struct FakeChangeGuard {
    confirms: bool,
    events: Mutex<Vec<GuardEvent>>,
    last_summary: Mutex<String>,
}

impl FakeChangeGuard {
    pub fn new(confirms: bool) -> Self {
        Self { confirms, events: Mutex::default(), last_summary: Mutex::default() }
    }

    pub fn events(&self) -> Vec<GuardEvent> {
        locked(&self.events).clone()
    }

    pub fn last_summary(&self) -> String {
        locked(&self.last_summary).clone()
    }
}

impl Default for FakeChangeGuard {
    fn default() -> Self {
        Self::new(true)
    }
}

impl IosDeviceChangeGuarding for FakeChangeGuard {
    fn confirm(&self, request: &ConfirmationRequest) -> TrailResult<()> {
        *locked(&self.last_summary) = request.summary.clone();
        if !self.confirms {
            return Err(request.required_error());
        }
        locked(&self.events).push(GuardEvent::Confirm(request.effect.clone()));
        Ok(())
    }

    fn record_restore(&self, key: DeviceRestoreKey, original: Value) -> TrailResult<()> {
        locked(&self.events).push(GuardEvent::Record(key, original));
        Ok(())
    }

    fn forget_restore(&self, key: &DeviceRestoreKey) -> TrailResult<()> {
        locked(&self.events).push(GuardEvent::Forget(key.clone()));
        Ok(())
    }
}
